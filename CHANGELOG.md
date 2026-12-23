# Changelog

All notable changes to this project will be documented in this file.

## Unreleased

### Fixed
- Events from users who allowed tracking now go to `tracking.datalyr.com`, the tracking domain the privacy manifest declares, with the advertising ID (IDFA). Since 2.1.16 every event went to `ingest.datalyr.com`, because the check that chose the host never read the IDFA. No events were lost.
- **The advertising ID is sent from the next app launch after the user allows tracking.** iOS opens the tracking domain only to app launches that start with tracking allowed: in the launch where the user taps "Allow", requests to it still fail. So an event goes to `tracking.datalyr.com` only when tracking was allowed when the app launched, is still allowed when the event is sent, and the event carries a real IDFA (an empty or all-zero value never counts). The SDK reads the permission when iOS loads it into the app, before your code runs, so it is correct even if your app shows the prompt before `initialize()`.
- In the launch where the user allows tracking, events go to `ingest.datalyr.com` at once, without the IDFA, with `att_status` 3. On the next launch the SDK sends `$att_status` once more (`resent: true`) with the IDFA, so the server can join the two. It uses one event id per grant, so a re-send cut short by the app being closed is counted once. Users who had already allowed tracking before this version get no extra event.
- Events sent without permission never carry the advertising ID, also with `useServerTracking: false`. They are otherwise unchanged, byte for byte, except in one short window (with the default `useServerTracking: true`): an event made before the user refused, or before tracking was turned off, and sent after it, has `att_status` and `advertiser_tracking_enabled` (also in `advertiser_data`) set to the permission at the moment it is sent, and no IDFA or AppLovin `alart`. This also covers retries and events saved by an earlier launch.
- If `tracking.datalyr.com` does not answer, or answers an HTTP error other than 429, the event is sent to `ingest.datalyr.com` at once, without the IDFA and with the same event id, and the tracking domain is skipped for 10 minutes. A 429, or a temporary error with `Retry-After`, follows the normal retry rules, waiting as long as the server asks; after 3 such answers in a row for one event, its next attempt goes to `ingest.datalyr.com` without the IDFA and the tracking domain is skipped for 10 minutes. A blocked request never holds later events.
- `initialize()` timing is unchanged. If you set your own `endpoint`, every event still goes there.

## [2.5.0] - 2026-12-23

No public function was removed or changed.

### Fixed
- An event with a number that is not a number (NaN) or infinite no longer crashes the app. That value is left out and the rest is sent.
- Crashes when attribution, screen or journey data was used from several threads at once.
- Waiting events are no longer lost when many are added at once, when an event is tracked while the SDK starts, or when one stored event cannot be read.
- `track()` returns once the event is saved and no longer waits for the network. `flush()` waits until sending is done or has to pause; it sends up to 100 events a minute.
- Setting the phone's clock back no longer holds waiting events back.
- Background time is given back when iOS ends it.
- An event that is being sent is no longer removed from a full queue.
- Apple Search Ads: `asa_country_or_region` and `asa_ad_id` are now sent, and `asa_region` is filled.
- SKAdNetwork: a negative or infinite revenue, or one that is not a number, now counts as the lowest amount instead of the highest.

### Changed
- Event data can be up to 200,000 bytes. Events over 32 KB were dropped before. The queue is now also limited by its total size, 32 KB for each place.
- A property has the same type whether its event was sent at once or first had to wait: dates are ISO 8601 text, `Decimal`, `CGFloat` and all whole numbers are numbers, and true and false from Objective-C are `true` and `false`. Check reports and filters that rely on the old text form of a date, or on `1` and `0`.
- Waiting events are stored in one file each. With 1,000 events waiting, adding one is about 100 times faster. Events stored by an older version are moved over at the first start. They are no longer part of a phone's backup, so a restored phone does not send them again. If you go back to an older version, it does not see events that are still waiting.
- The privacy manifest also declares the name, which `identify()` sends when you pass one. If you do, check your App Store privacy answers.
- `Package.swift` no longer lists tvOS and watchOS. The SDK never compiled there. iOS 13 and macOS 10.15 (for building and testing packages on a Mac) stay.

## [2.4.0] - 2026-12-16

Minor version. Every new option is off by default: with no config change the SDK behaves as 2.3.0.

### Added
- `DatalyrConfig.ipEchoHost` (default nil = off). When set, and the install lookup answers a miss that carries `install_alt_ip_shadow: true`, the SDK asks that IPv4-only host once per install (`GET /attribution/ip-echo`, 3 s limit, no API key or identifier) for a server-signed token naming the phone's IPv4 address, and attaches it as `ip_v4_token` to the `$attribution_match` miss event. That miss event is then sent from the background once the echo answers or times out; `initialize()` does not wait for it. No raw IP is read or sent by the SDK. Never asked after an `att_not_authorized` answer or on a match. Server support pending.
- When `DatalyrConfig.ipEchoHost` is set (the same opt-in as the IP echo; default nil = not sent, and the lookup body is unchanged), the install lookup (`POST /attribution/deferred-lookup`) also sends `install_time`: the install's first SDK launch as ISO 8601 UTC with milliseconds, on the first lookup and on every retry (later launches, the first-hour timeout retry, the re-run after an ATT grant). The server can then judge a late retry against the install moment. Omitted when the install time is unknown. Server support pending; servers that do not read it ignore it.
- `appAccountToken()` (and `datalyrAppAccountToken()`): a UUID the app can pass as StoreKit 2's `appAccountToken` purchase option. It is the UUID inside the install's anonymous id (`anon_<UUID>`), so it maps back to the id events already carry; it changes on `reset()`, and is nil before `initialize()`. The SDK does not call StoreKit or change any purchase.

## [2.3.0] - 2026-11-25

Minor version: event retries (#9), the install-lookup change (#8), the SKAdNetwork fixes and the main-thread fix, released together.

### Fixed
- `initialize()` no longer waits on the event endpoint. When the phone had a network but the endpoint refused or hung the connection (captive Wi-Fi, an ingest outage), `initialize()` waited for the first event send, up to 30 s (the session's 2 × 15 s timeout), before it returned. With no network at all it already returned at once. **Behaviour change:** the events `initialize()` makes (events tracked before it, `session_start`, `$attribution_match`, `app_install`, replayed `identify`/`alias`) are saved to the queue before it returns and sent in the background right after, in the same order, instead of before it returns. `datalyrDidInitialize` therefore fires before they are delivered. Delivery is unchanged: each event is saved before `initialize()` returns, keeps its event id, and is retried like any other event (after 10 failed attempts it moves to the dead-letter store, which is replayed on at most 3 later launches and keeps events for at most 7 days). Events the app tracks while `initialize()` is still running are saved at once and sent when it ends. `initialize()` still waits for the install lookup (at most 10 s) on every launch where the lookup is still owed: the first launch, and up to 3 launches within 7 days of install if earlier attempts failed. On those launches the app's own events can wait up to about 10 s before they are sent. `app_install` can then carry the lookup's match. `track()` and `flush()` outside start-up are unchanged.
- `initializeWithSKAdNetwork(config:template:)` and `configureWithSKAdNetwork(...)` now keep every field of the caller's config and set only `skadTemplate`. They used to rebuild the config and drop `existingUserHint` and `useServerTracking`, so an existing user on this path was sent as `app_install` instead of `$sdk_first_launch_existing`. **Check your config:** on this SKAdNetwork start-up path `useServerTracking: false` is now honoured, so events go to your own `endpoint` in the older payload shape, as `initialize()` already does. If you set `useServerTracking: false` but still point at DATALYR's endpoint, remove it.
- `AdAttributionKitBridge.updatePostbackConversionValue`, `updateConversionValue(_:)` and `registerForAttribution()` now use the same stored high-water as the SDK's own conversion-value updates. A value not higher than the last one is skipped without an error, so a conversion value never goes down. A value outside 0-63 passed to `updateConversionValue(_:)` is ignored. A `lockWindow: true` call with a value that is not higher sends the lock at the stored value. A lock sent through the bridge goes to Apple as asked but does not stop later values (SKAN 4 windows 2 and 3). Registration sends its 0/low value once per install and never after a higher value, including the registration `initialize()` runs. Signatures and errors are unchanged.
- SDK error messages print only when `debug` is on, including the Apple Search Ads fetch error and the "skadTemplate not set" message that `trackPurchase` / `trackSubscription` printed in every app without SKAdNetwork. The one-off warning about ignored configuration options still prints at `initialize()`.
- Building an event no longer waits for the main thread on iOS. `track()`, and with it `identify()`, `bindProviderIdentity()` and `updateTrackingAuthorization(status:)`, read `UIDevice` / `UIScreen` inside an `async` function, where Swift hops to the main actor for those properties. Each event therefore waited for the main thread. An app that blocked the main thread waiting on one of these calls deadlocked, and events built while main was busy were delayed. The values are now read synchronously on the calling thread, as `getDeviceInfo()` already did. The event properties are unchanged. The session start in auto events had the same wait for `os_version` and is fixed the same way.

### Changed
- The two `configure(apiKey:...)` overloads are one function with default arguments. Every earlier call form still compiles and builds the same config.
- The deferred web-to-app lookup (`POST /attribution/deferred-lookup`) sends the SDK's `anonymous_id` (the id every event already carries), so the server can tell a repeat lookup from this install apart from another install on the same network.
- A lookup that gets no usable answer is reported as `$attribution_match` with `reason: request_failed` plus `error_class` (`timeout`, `network`, `http_4xx`, `http_5xx`, `decode`), `error_code` or `http_status`, and `elapsed_ms`. HTTP errors, unreadable answers and non-HTTP responses, which sent no event before, now send this one.
- A lookup that times out in the first hour after install is sent once more (same counted attempt) in the background after `app_install`. `initialize()` still waits for at most one lookup (10 s), as in 2.2.0. The retry's outcome carries `timeout_retry: true`, and a match it finds is sent as `$web_attribution_matched` after `app_install`.
- Events are kept on a 5xx, 503, 429, 408, timeout or network error (offline, DNS, TLS, cancelled) and retried with the same event id. A send is one request; the queue waits for `Retry-After` (as a minimum, plus 0–25% jitter, capped at 300 s) or a backoff that doubles from `retryDelay` to 300 s. The first request that does not deliver pauses the batch, so an outage is probed with one request at a time.
- An event moves to the dead-letter store only after 10 failed attempts (about 8–10 minutes; `maxRetries` can raise this, not lower it). 429 and 408 spend no attempt. Before, an event was dead-lettered after about 30 s of 5xx.
- Any 2xx counts as delivered (before: only 200 and 201; a 202 or 204 was sent again).
- 401, 403 and 404 are kept and retried for 10 minutes, then dropped and counted. DATALYR's ingest never answers 404, so a 404 means a misroute in front of it and is no longer reported as an authentication failure.
- Any other 4xx (400, 405, 413, 415, 422, …) is dropped at once and counted; before, it was re-sent about 12 times over several launches.
- When the dead-letter store (100) is full, the oldest event that is not a purchase, subscription, checkout, install or value-bearing event is dropped, and counted. Replayed dead letters are saved in the queue before they are removed from the store, so a kill during launch loses nothing.
- `datalyrDidFailToSendEvent` now also fires for final refusals and for 401/403/404 after 10 minutes.

### Deprecated
- `getDeferredAttributionData()` and `getLastError()`: both always return nil. They keep working.

### Added
- `QueueStats.droppedEvents` and `QueueStats.droppedEventsByReason` (`rejected`, `refused`, `dead_letter_full`, `dead_letter_expired`), kept across launches. `QueuedEvent.authRefusedSince`.

### Release note
- Do not re-track an event from `datalyrDidFailToSendEvent`. An app that does so would now loop on a final refusal (400, 413, …): each re-tracked copy is refused again and reported again.

## [2.2.0] - 2026-10-30

### Changed
- The first SDK launch on a device is now classified before the SDK writes any id of its own. The test is whether a run of the app already happened here: app folders and files were created before this process started. Those are WebKit, Cookies, HTTPStorages, the URL cache, the preferences plist, and the top level of Documents and Application Support. Folders matter most, because files saved atomically get a new date on every save. StoreKit 2 `AppTransaction` (iOS 16+, production only, 3 s hard cap, never `refresh()`) and the app bundle's date against the data container's are cross-checks. The result is stored, so a kill before the event is queued re-fires the same class.
- An existing user who updated into a build with the SDK no longer sends `app_install`. That launch sends `$sdk_first_launch_existing` with `install_type: existing_user`, `detection_method`, a coarse `prior_install_age` and, when known, `original_app_version`. It carries no click ids, UTMs or Search Ads data. That device never sends `$asa_attribution`, and its later events carry no Search Ads data (an old install's). Previously every existing user's first launch after the SDK was added was reported as an install.
- `app_install` now carries `install_type` and `detection_method`, plus `prior_install_age` / `original_app_version` when known.
    - `install_type` is `new`, `reinstall` or `unknown`.
    - A reinstall is a fresh install on this device where the App Store record shows this Apple Account got the app at least a day before. That also covers a new device or a Family Sharing member.
    - An earlier run less than a day before this launch is `unknown`, and is still sent like an install. This covers apps that start the SDK only after consent or login.
- For an existing user, the deferred web-to-app IP lookup is marked resolved and never runs.

### Added
- `DatalyrConfig(existingUserHint:)`: an optional closure the app can use to say whether the person already used the app before it shipped DATALYR (for example a stored login token). It is read once, on the first SDK launch only, on the thread `initialize()` runs on, so keep it cheap and free of UI work. Only `true` changes the result; `false` and `nil` leave the decision to the device signals. Recommended for apps that start the SDK only after consent or login.

### Notes
- App extensions have their own container, so an extension's first SDK launch reads as new. This was already the case before 2.2.0.

### Privacy
- The privacy manifest declares `NSPrivacyAccessedAPICategoryFileTimestamp` with reason `C617.1` (timestamps of files inside the app container). Raw dates are never sent, only the age bucket.

## [2.1.19] - 2026-10-29

### Added
- `identify(_:properties:provisional:)` (and `datalyrIdentify(_:properties:provisional:)`). Pass `provisional: true` for the app's own pre-login ID (a guest or device ID assigned before sign-in). A provisional ID is ignored while a signed-in (non-provisional) user is identified, so re-sending it on launch never overrides the account. Replacing it with the real account ID, or with another provisional ID, does not run the account-switch `reset()`. Every event sent while it is current, `$identify` included, carries `properties.$provisional_user_id = true`; a caller-supplied value for that key is always dropped. The flag is persisted as `provisional:<hash of the user id>` and honoured only for that user id (a downgrade that signs in another user, or a kill between writes, leaves the user signed in). It is cleared by `reset()`, by a non-provisional `identify()` and by `alias()`. While a provisional ID is current, `alias(newId)` without `previousId` is handled as `identify(newId)`, so no `$alias` is sent from the guest ID. No `$alias` is sent. `identify` / `alias` / `reset` are now serialised, so a guest identify racing a sign-in can no longer overwrite the account. Calls without `provisional` behave as in 2.1.18, and their identify dedup key is unchanged.
- `syncRevenueCatAttributes(_:)` / `syncSuperwallAttributes(_:)` (instance and static; `nil` unregisters). The handler is called asynchronously on the main thread (never inline, never awaited, so a blocked main thread cannot deadlock the SDK): after registration (or when `initialize()` finishes), and just after each `reset()` (once per account switch inside `identify()`), web→app attribution match, `bindProviderIdentity()` and `updateTrackingAuthorization(status:)`. Attributes are built at delivery time, so a delivery never carries an older `datalyr_id`. After a reset the RevenueCat dictionary sets the previous user's attribution keys to `""` (RevenueCat deletes them); Superwall is not sent empty values. Before this, apps set the attributes once, and after `reset()` rotated the anonymous ID the provider kept the old `datalyr_id`. Order: on login `Purchases.shared.logIn` / `Superwall.shared.identify(userId:)` FIRST, then `identify()`; on logout `Purchases.shared.logOut()` / `Superwall.shared.reset()` FIRST, then `reset()`.

### Fixed
- A web-attribution answer (`identify()` email lookup or the deferred IP lookup) that arrives after `reset()` (logout or an account switch) is dropped: no `$web_attribution_matched` on the new anonymous ID, no merge of the previous user's click IDs, no push to the provider, no checked-marker. On a match, the attribution is merged before the bridge event is sent, so a `reset()` while that send is slow clears it.
- `$identify` / `$alias` are built while identity changes are serialised but sent after, so a `reset()` never waits behind an event upload.
- The web-attribution self-match guard (deferred IP lookup and `identify()` email lookup) compared the matched `visitor_id` with the SDK's `visitorId`, which is never sent. The server keys SDK events on `anonymousId`, so the guard never fired and this install's own events reflected back were recorded as a web match. It now compares with `anonymousId` (and still with `visitorId`); a self-match is reported as `$attribution_match` with `reason: self_match` and is not merged.

### Docs
- README / QUICKSTART: sync handlers, login and logout ordering, provisional IDs, set the attributes and identify before showing the paywall. RevenueCat's `datalyr_id` key documented (the old `$datalyrId` row was stale since the key changed).

## [2.1.18] - 2026-10-13

### Added
- The deferred web→app lookup (`POST /attribution/deferred-lookup`) sends `att_status` (0 notDetermined, 1 restricted, 2 denied, 3 authorized) as a number. It is read live from `ATTrackingManager` right before the request, not taken from the value cached at `initialize()`.
- After an `att_not_authorized` answer, the lookup runs again as soon as tracking becomes authorized: after `requestTrackingAuthorization()`, after `updateTrackingAuthorization(status:)`, and when the app becomes active after the app called `ATTrackingManager` itself. Only while the install is inside the 7-day window, unresolved, and has attempts left. Only one lookup is in flight at a time; a grant during an in-flight lookup queues one re-run. Without an `att_not_authorized` answer a grant triggers nothing, so workspaces that match without ATT see the 2.1.17 behaviour.

### Changed
- An `att_not_authorized` answer (the workspace matches iOS installs only with ATT authorized) no longer ends the lookup and no longer uses up one of the 3 attempts (when the request carried a status other than 3). The lookup is asked again on each launch for up to 7 days after install, so an install matches on its next launch if the workspace turns on matching without ATT. It is reported as `$attribution_match` with `reason: att_not_authorized` once per install per ATT status.
- The ATT status cached on events (`att_status`, `idfa`) is refreshed whenever the app becomes active, so a grant made outside the SDK is picked up without a relaunch.
- Device context is sent as `properties.device_context` (was `properties.fingerprint`). Ingest reads both, so older builds keep working. With `useServerTracking: false` (posting to your own endpoint) the payload carries the device context under both `device_context` and the old `fingerprintData`, so an endpoint reading either keeps working. Events already queued on disk still decode: the on-disk key is unchanged and decoding accepts both.
- The identify dedup state is named `lastIdentityKey` in code; the stored key string is unchanged, so existing installs keep their state.

### Fixed
- The cached advertiser data (IDFA, ATT status) was read and written from several threads without a lock. It is now locked, and each event takes one snapshot, so `alart`, `idfa` and `att_status` on an event always agree.
- Privacy manifest comment said the ingest and API domains were listed as tracking domains. They are not, on purpose: a listed host is blocked until ATT is authorized, which would stop events and the lookup. Declarations are unchanged.
- README / QUICKSTART said the IP match window is 24 hours. The SDK asks for up to 7 days after install, and the server can match clicks up to 7 days old.

## [2.1.17] - 2026-10-11

### Added
- LinkedIn: deep links capture `li_fat_id`, the param LinkedIn actually appends, as `AttributionData.liFatId` (wire key `li_fat_id`).
- Snapchat: `ScCid` / `sccid` / `sclid` are captured as `sclid` (previously ignored).
- AppLovin: `aleid` (click id) and `alart` (app-user id) are captured verbatim and persisted. `aleid` rides every event like the other click ids. `alart` is a persistent per-user id, so it is sent only on `app_install` and `$deep_link` (and on `$web_attribution_matched` when the lookup response itself carries one), never on general events, and only when App Tracking Transparency is authorized. With ATT not determined, restricted or denied it stays on the device and is removed from every outgoing event, whatever its source.
- Privacy manifest: declares `NSPrivacyCollectedDataTypeUserID` (Linked, Tracking; Analytics + Third-Party Advertising), covering `alart` and the user id passed to `identify()`.
- The web-attribution match response (deferred IP lookup and `identify()` email lookup) now gap-fills `twclid`, `li_fat_id`, `sclid` and `aleid` into the persisted attribution and sends them on `$web_attribution_matched` (only when present; a `null` from the API adds no key). The API already returned the first three; they were dropped.
- The first/last touch carries a `clickIdType` for every click id, not only `fbclid` / `gclid` / `ttclid`. Those three keep their precedence; the rest follow the web SDK's order (`gbraid`, `wbraid`, `oppref`, `msclkid`, `twclid`, `li_fat_id`, `sclid`, `dclid`), then `aleid`. `TouchAttribution` gains `twclid`, `liFatId`, `sclid`, `aleid`, and its `gbraid` / `wbraid` / `oppref` are now filled.

### Changed
- `li_click_id` is no longer captured from deep links (LinkedIn never sends it) and no longer sent. A value persisted by 2.1.16 or earlier is read once, moved to `li_fat_id` (an existing `li_fat_id` wins), and re-saved without the legacy key.
- `AttributionData.liClickId` is deprecated and now aliases `liFatId`.

### Fixed
- A link with only a click id (no `utm_source` / `lyr`) now records the first/last touch. The startup gate checked only `utm_source`, `fbclid`, `gclid` and `lyr`, and `JourneyManager.recordAttribution` checked `source` / `clickId` / `campaign` / `lyr` while nothing set `clickId`, so even a bare `?fbclid=` link (the default Meta ad shape) recorded no touch. Both gates now accept any click id; `alart` alone still records none.
- Deep-link params with an empty value (`?sclid=`) are ignored instead of stored. An empty value became the touch's click type and overwrote a real stored id. (The RN SDK already ignored them.)

### Notes
- Raw `sccid` / `ScCid` / `li_click_id` keys (from older SDK builds or `$deep_link` params) are normalised to `sclid` / `li_fat_id` server-side by ingest. No SDK change is needed for them.

## [2.1.16] - 2026-09-03

### Fixed
- App Store upload rejects a manifest with `NSPrivacyTracking` true and an empty `NSPrivacyTrackingDomains` (ITMS-91064). The manifest now lists `tracking.datalyr.com` only, and the SDK sends only IDFA-bearing events (ATT already authorized) to that host; every other event still goes to `ingest.datalyr.com`, which iOS never blocks. Same backend handler.

## [2.1.15] - 2026-09-03

### Added
- AdAttributionKit is now actually called: on iOS 17.4+ every conversion value goes to both `SKAdNetwork.updatePostbackConversionValue` and `AdAttributionKit.Postback.updateConversionValue` (best-effort; SKAdNetwork stays the authority for the high-water guard). On iOS 18+ `updateReengagementConversionValue` sends a real `PostbackUpdate(conversionTypes: [.reengagement])`; on 17.4-17.x it throws `unsupportedIOSVersion` instead of silently re-sending the install value. `reengagement_available` now reports iOS 18+. AdAttributionKit is weak-linked (`weak_frameworks` for CocoaPods; the toolchain weak-links automatically for SPM).

### Fixed
- `swift build` on a macOS host failed (`SKAdNetwork is unavailable in macOS`) even though `Package.swift` declares macOS/tvOS/watchOS. The SKAdNetwork bridge/tracker is now compiled only `#if os(iOS)` with a no-op `UnifiedAttributionTracker` elsewhere, and the ATT status reads carry a `macOS 11` availability. Declared platforms unchanged.
- Dead-letter replay is now bounded. Every launch re-enqueued the whole dead-letter store with no cap, so a permanently-rejected event (400/413) cycled dead-letter → replay → dead-letter forever. `QueuedEvent` gains `replayCount` (decodes as 0 for existing entries); entries replayed 3× or older than 7 days are dropped and the drop count is logged once. Mirrors the RN SDK.
- The drain loop stopped early when an event was enqueued mid-batch: progress was judged by before/after queue length, so a concurrent `track()` made a fully-delivered batch look like "no progress". It now counts events actually removed.
- Apple Search Ads attribution is persisted (`datalyr_asa_attribution`) after the first successful fetch and loaded at init, so later launches have `asa_*` immediately and never re-fetch from Apple. When the fetch lands after `app_install` already went out (the common first-launch case), the SDK emits a follow-up `$asa_attribution` event carrying the same `asa_*` properties.
- The one-time SKAdNetwork registration flag (`isRegistered` / `datalyr_skan_registered`) was set before the OS answered, so a rejected registration was never retried. It is now set only in the completion on success.
- Calling `trackPurchase` / `trackSubscription` / `trackWithSKAdNetwork` without `skadTemplate` logged only under `debug`. It now logs once per process, unconditionally: "skadTemplate not set — SKAdNetwork conversion values are disabled…".
- `DatalyrSDKDelegate` wiring: `datalyrDidUpdateConversionValue` now fires from `trackWithSKAdNetwork` when a value is applied, and `datalyrDidFailToSendEvent` (previously never called) fires when an event is moved to dead-letter (retry budget exhausted or evicted by overflow) with a `DatalyrQueueError` / the last transport error.
- README/QUICKSTART: the framework table now says "SKAdNetwork 4 postback APIs (AdAttributionKit-compatible)" instead of claiming AdAttributionKit on 17.4+; the troubleshooting list no longer tells the advertised app to add `SKAdNetworkItems` (publisher-app key); the "add your own privacy manifest" CocoaPods warnings are gone now that the pod ships it.
- `PrivacyInfo.xcprivacy` no longer lists `ingest.datalyr.com` / `api.datalyr.com` under `NSPrivacyTrackingDomains`. iOS fails requests to listed tracking domains until the user grants ATT, so SPM installs since 2.1.8 could not deliver `app_install`, sessions or the deferred lookup for un-prompted or denied users. `NSPrivacyTracking` stays true; IDFA is still gated on ATT in code.
- CocoaPods installs now ship the privacy manifest (`resource_bundles`); AdServices is weak-linked only.
- `getSuperwallAttributes()` / `getRevenueCatAttributes()` set `datalyr_id` to the internal `visitorId`, which is never sent to the server (the wire carries `anonymousId`, stored as `visitor_id`). The webhook visitor-id leg could therefore never match. Now sends `anonymousId`.

## [2.1.14] - 2026-08-25

### Fixed
- **The deferred web→app lookup stopped asking two hours before the server stopped
  answering.** `AttributionManager.deferredLookupWindow` was 60 minutes against a server
  configured for 180 (`DEFERRED_IP_MATCH_WINDOW_MINUTES` in `api/wrangler.toml`), and its
  comment asserted the server default was 60. Two thirds of the eligible window was
  discarded, on exactly the segment where the tail lives: a store download over cellular,
  or the ordinary install-now-open-later. The bound is now 180, inside the server's own
  5–360 clamp so a raised server value cannot silently outrun it again.

### Added
- **Device-fingerprint matching opens the server's 7-day tier-2 window.** The deferred
  lookup now sends the device's exact os_version / model / language / timezone
  (`getDeviceInfo()` + `Locale.preferredLanguages`). The server compares
  them with the click: store clicks up to 7 days old can now match, gated by a threshold,
  a margin over the runner-up, and at least one agreeing device signal — misses report
  `below_threshold` or `ambiguous`. `deferredLookupWindow` widens 180 min → 7 days to
  match (the click history is server-side; a device offline at install can still recover
  attribution days later), and a `no_candidates` answer inside the first hour after
  install stays eligible for one more launch instead of burning the install's one shot
  on ingest lag. Old SDKs send no fingerprint, so for them the server's behavior is
  byte-identical to before. Kept in lockstep with the RN SDK.
- **`getSuperwallAttributes()` / `getRevenueCatAttributes()` carry the ad entity ids.**
  Both helpers re-list fields by hand, and neither was updated when the ids landed: they
  emitted `campaign`/`$campaign` (the campaign NAME) with no id equivalent at all, so a
  Superwall audience filter or a RevenueCat-sourced conversion could only ever be keyed
  by a name that breaks on rename. `campaign_id`, `adset_id`, `ad_id`, `placement` and
  `site_source_name` are now emitted alongside the providers' reserved keys. (Third
  instance found of the same class: a boundary that copies attribution into a fixed-shape
  object and silently drops whatever the list does not name.)
- **Ad entity IDs cross the web→app bridge.** `campaign_id`, `adset_id`, `ad_id`,
  `placement` and `site_source_name` are now merged from the lookup response into
  persisted attribution, so they ride every later event and reach `getSuperwallAttributes()`
  / `getRevenueCatAttributes()` (whose `adgroup` / `ad` keys existed but were always
  empty). Ad identity previously reached revenue only as NAMES via the UTMs, and a name
  join back to synced spend breaks retroactively for a whole reporting period the moment a
  buyer renames a campaign mid-flight. `placement` and `site_source_name` are new fields on
  `AttributionData`; `placement` is Meta's placement NAME and is distinct from the existing
  numeric `placementId`.
- **`$attribution_match` reports every match attempt, matched or not.** A miss used to be a
  debug log and nothing else, so the only installs producing an event were the ones that
  matched — which makes the match rate uncomputable from event data, and a matcher whose
  threshold nobody can observe is a matcher nobody can tune. Carries `matched`, `reason`
  (`matched` / `no_candidates` / `no_web_traffic` / `request_failed` / `identity_only` /
  `self_match` / `not_enabled`), `match_candidates`, `match_score` and
  `match_window_minutes`. It is deliberately separate from `$web_attribution_matched`,
  which stays the bridge event downstream readers consume and still fires only on a real
  match.

## [2.1.13] - 2026-08-04 (entry added later)

### Fixed
- The deferred web→app attribution lookup is retried on later launches until the server gives a definitive answer. It used to run once at first launch, so a first launch with no network lost it for good. Retries stop at the server's 60-minute match window or after a fixed number of attempts. A 200 answer (match or no match) or a 4xx resolves it; transport errors and 5xx stay eligible. The state is not cleared by `reset()`.

## [2.1.12] - 2026-08-01 (entry added later)

### Added
- `bindProviderIdentity(namespace:providerUserId:)`: sends `$provider_identity_bound` with the provider's user id in `external_ids`, so RevenueCat / Superwall webhooks can be matched to the person without forwarding `datalyr_id`.

### Fixed
- The RevenueCat attribute key is `datalyr_id` (was `$datalyrId`). RevenueCat drops unknown `$` keys, so the id never reached the webhook.

## [2.1.11] - 2026-07-25

### Fixed
- **A failed web attribution lookup can retry again.** 2.1.10's redundant-identify early return
  sat immediately before the only call site of `fetchAndMergeWebAttribution`, which marks an
  email "checked" only after an HTTP 200 precisely so a transient failure retries on the next
  `identify()`. That retry became unreachable, so a single 5xx or timeout lost web→app
  attribution for the entire lifetime of the install. The lookup now runs on every `identify()`;
  after a 200 its own marker short-circuits it before any network I/O, so the request volume
  2.1.10 removed stays removed.

### Changed
- **The SDK version is written in exactly one place** (`DatalyrVersion.current`). It was four
  independent literals — the envelope's `context.version`, `properties.sdk_version`, an
  `app_install`-only second stamp, and the `User-Agent` — plus a fifth stale one in a thrown
  error message. They had drifted apart. `scripts/validate.sh` now fails the build
  if the Swift constant and the podspec disagree, or if any version literal reappears in
  `Sources/`.

## [2.1.10] - 2026-07-25

### Fixed
- **`identify()` no longer re-emits unchanged identity.** Every call emitted a
  `$identify` event and ran the web-attribution lookup, even for exact
  repeats. Apps that call identify on each launch or screen sent many identical events.
  Identity is now fingerprinted on visitorId|userId|sorted-traits: an exact
  repeat is skipped, any change still emits, a visitor rotation always
  re-emits (links are never lost), and `reset()` clears it so logout→login
  relinks.

## [2.1.9] - 2026-07-25

### Added
- **Attribution on every event.** `createEventPayload` now merges persisted
  attribution (click ids, UTMs, lyr) into every event's payload — previously
  campaign context existed only on `app_install`, so purchases carried none.
  Caller-supplied properties always win on key collision.

### Fixed
- **`AttributionData.toDictionary()` emits wire keys.** Mirror reflection
  produced Swift property names (`utmSource`); now encodes through Codable so
  keys are the snake_case CodingKeys (`utm_source`) the ingest contract reads.
- **Web-attribution bridge guards.** Both lookup paths (email and deferred/IP)
  no longer merge or fire `$web_attribution_matched` when the server result is
  identity-only or points at this SDK's own visitor id.
- **SKAN high-water commits only after the OS accepts.** A transient
  `SKAdNetwork` error no longer permanently swallows that conversion value.

## [2.1.8] - 2026-07-12

### Changed
- **`PrivacyInfo.xcprivacy` now accurately declares tracking.** The manifest said
  `NSPrivacyTracking=false` with empty domains and every data type `Linked/Tracking=false`,
  while the SDK reads the IDFA when ATT-authorized, attaches it to events, and forwards
  click-ids / hashed email+phone / purchases to third-party ad CAPI. It now declares
  `NSPrivacyTracking=true`, the `ingest.datalyr.com`/`api.datalyr.com` tracking domains, and
  DeviceID / EmailAddress / PhoneNumber / PurchaseHistory / CoarseLocation / ProductInteraction
  as Linked+Tracking (Analytics + ThirdPartyAdvertising). **App Store implication:** apps
  embedding this SDK must reflect this tracking in their App Privacy "nutrition label"; this
  reflects behavior that was already occurring.

### Added
- **`schema_version` envelope stamp.** Every event now carries `schema_version = 1`,
  the first canonical envelope version shared across the whole SDK fleet (web/node/RN/iOS), so
  the ingest contract layer can key on one version marker.
- **Caller-supplied `event_id` for idempotent delivery.** If `eventData["event_id"]` is a
  non-empty string it becomes the wire `eventId` (and is stripped from properties), mirroring the
  Node SDK — so a client that double-tracks a purchase alongside a Stripe/RevenueCat webhook has a
  deterministic server-side dedup key. Omitted/empty → a fresh UUID (unchanged).
- **Re-engagement deep links now emit a `$deep_link` event.** `handleDeepLink` persisted
  the extracted `fbclid`/`gclid`/`ttclid`/`lyr` locally (and surfaced them to Superwall/RevenueCat
  client attributes) but fired **no event**, and `createEventPayload` merges attribution only
  into `app_install` — so a day-5 post-install ad-click deep link never reached Datalyr ingest,
  and server attribution / CAPI couldn't see the re-engagement touch. `handleDeepLink` now
  returns the extracted params and the SDK emits a `$deep_link` event (`source: "deep_link"` +
  the click-ids + lyr) from both the live and the buffered/replayed paths.

### Fixed
- **`identify()` now accepts camelCase `phoneNumber`.** It read only
  `properties["phone"]` (unlike `firstName`/`lastName`, which already fell back to camelCase), so a
  caller passing `phoneNumber` lost the phone advanced-matching signal on iOS. Added the
  `phoneNumber → phone` fallback, matching the RN SDK.
- **`app_install` is protected from queue-overflow eviction.** `isCriticalEvent`
  keyed on revenue names / value keys only, so `app_install` (no value key) was non-critical and
  could be evicted from a large first-launch offline backlog, then dropped by `deadLetter`'s
  `suffix(100)` — permanently losing install attribution (the exact loss the overflow guard targets). The
  install family is now treated as critical alongside revenue events.
- **Event names with spaces are normalized, not dropped.** `validateEventName`
  rejected any name containing a space, so `track("Order Completed")` was silently discarded on
  iOS while the RN bare build recorded it. `track()` now normalizes at entry (trim + collapse
  whitespace runs → a single underscore, mirroring the RN/web `normalizeEventName`), so
  `"Order Completed"` records as `"Order_Completed"`. `$`-system / dotted / hyphenated names are
  untouched; an all-whitespace name still normalizes to empty and is rejected. The pre-init buffer
  stores the normalized name (re-normalizing on drain is idempotent).
- **`initialize()` double-entry guard.** `guard !initialized` read a flag that isn't set until
  the *end* of init, so two concurrent `initialize()` calls could both pass it and run the whole
  async setup twice (duplicate timers / AppState listeners / `app_install`). Initialization is now
  atomically claimed under `preInitLock` via a dedicated `initializing` latch; a re-entrant call
  returns early, and the latch is released on any early throw/return (e.g. empty `apiKey`) so a
  failed init can still be retried.
- **Data loss: the install flag was written BEFORE `app_install` was enqueued.** A
  crash/kill between the flag write and the enqueue lost `app_install` — install attribution, the
  single most valuable mobile event — permanently. The flag is now set AFTER `track()` returns
  (event durably queued), so an interrupted first launch re-fires `app_install` next launch.
- **Identity bleed: `reset()` didn't clear the multi-touch journey.** It wiped current
  attribution but left the persisted journey (touchpoints / first-last touch), so a
  logout→login-as-B carried user A's journey into B. `reset()` now also calls
  `JourneyManager.clearJourney()`.
- **Data loss: a launch-time `track()` could be lost to an init race.** `track()`
  read `initialized` in a `guard` *outside* `preInitLock`, then appended to `preInitQueue`
  *inside* the lock without re-checking — so `initialize()`'s atomic drain (which empties the
  buffer and sets `initialized=true` under the same lock) could interleave, and the event
  landed in the already-drained buffer and was never sent. `track()` is the highest-volume
  path and fires exactly at launch. It now re-checks `initialized` inside the lock (mirroring
  `identify()`/`alias()`/`routeDeepLink()`): if init won the race, it falls through to normal
  processing instead of buffering into the void.
- **Data loss: a full event queue silently dropped the oldest event with no
  dead-letter.** `enqueue()` did a bare `queue.removeFirst()` (+ debug log) once
  `maxQueueSize` (default **100**) was reached — oldest-first is the offline backlog, so any
  offline period producing >100 events lost everything beyond the newest 100, purchases
  included. Now: the default cap is **1000**; an overflow evicts the oldest **non-critical**
  event first (purchases / value-bearing conversions are retained) and routes the evicted
  event through `deadLetter()` (capped, replayed on the next launch) instead of dropping it.
- **Data loss: the client-side rate limiter dropped burst/backlog events —
  including purchases — instead of pacing them.** The fixed-window `RateLimiter` THREW
  `rateLimitExceeded` past 100 events/min, `shouldRetry` classified that as non-retryable
  (the send failed on its first attempt), and the queue burned one of its 3 retries per
  drain pass — so an offline (airplane-mode) backlog of >100 events draining in one burst
  dead-lettered the overflow. The limiter is now a sliding 60s window that WAITS
  (backpressure) until a slot frees — bounded, so a send can never hang; past the bound it
  proceeds and defers to the server's 429, which is already handled as retry-free
  backpressure. A backlog now delivers ALL events with zero dead-letters, just
  slower. Mirrors the React Native SDK's `enforceRateLimit()` fix.

## [2.1.7] - 2026-06-10

Fixes a host-app crash,
several SKAN under-reporting bugs, dead session/flush timers, pre-init drop paths, and
cross-user identity contamination. 14 new XCTests (85 total, green).

### Fixed
- **Crash: `track()`/`identify()` could crash the host app on `Date`/`URL`/`UUID`
  property values.** `validateEventData` and `persistUserData` called
  `JSONSerialization.data(withJSONObject:)` on the raw caller dict, which raises an
  *uncatchable* Objective-C `NSInvalidArgumentException` for non-JSON types (the `do/catch`
  never fires). Now guarded with `isValidJSONObject` and sanitized to the wire shape
  (`Date`→ISO8601, `URL`→absoluteString) — these are SDK-supported inputs, so they're kept,
  not rejected, and never crash.
- **SKAN: conversion value reset to 0/low on every cold launch (iOS 17.4+).** The
  per-launch AdAttributionKit registration sent `updatePostbackConversionValue(0, .low, …)`
  each time, clobbering any in-window value. The 0-value registration now fires **once per
  install** (persisted flag).
- **SKAN: the main `trackWithSKAdNetwork` path bypassed the monotonic/lock guard.**
  It called the OS update APIs directly, so a later low-funnel event (e.g. `view_item`)
  downgraded an earlier higher value. It now routes through a single guarded updater that
  **persists the high-water fine+coarse+locked across launches** and only sends increases.
  (Encoder bit schema unchanged.)
- **SKAN: integer `revenue`/`value` silently lost its tier.** `as? Double` returns
  nil for a native `Int`; now read via `NSNumber` so `["revenue": 50]` encodes the tier.
- **Sessions: the inactivity-timeout `session_end` timer never fired.**
  `AutoEventsManager` still used `Timer.scheduledTimer` from runloop-less cooperative
  threads; replaced with a `DispatchSourceTimer` (mirrors the queue fix).
- **Sessions: timeout measured session AGE, not inactivity, and AutoEvents
  rotation never synced back to the SDK.** Last-activity now anchors the timeout (the stored
  session timestamp is bumped on each tracked event), and AutoEvents pushes a freshly-minted
  session id back to the SDK so payloads/`context.session_id` stay in lockstep.
- **Deep links: install-moment deep links were dropped if `handleDeepLink` ran
  before `initialize()` finished.** URLs are now buffered and replayed before
  `checkAndTrackInstall()`, so `app_install` carries the launch deep link's params.
- **Identity: pre-init `identify()`/`alias()` were silently dropped** (unlike
  `track()`). They're now buffered and replayed after init.
- **Identity: pre-init drain TOCTOU.** `initialized = true` and the buffer
  snapshot+clear now happen in the same lock critical section, so a racing call can't append
  after the drain and be lost.
- **Identity: `reset()` never rotated `anonymousId`** — the server's visitor key — so
  logout→login on a shared device merged two users server-side. `reset()` now regenerates
  `anon_<uuid>` (mirrors the Node SDK), clears the SKAN window, and drops the
  web-attribution-checked marker.
- **Identity: no-arg `alias()` defaulted `previousId` to `visitorId`**, which the
  server never keys anonymous events on. Defaults to `currentUserId ?? anonymousId` so the
  link resolves real pre-alias events.
- **Attribution: web→app merge dropped `gbraid`/`wbraid`/`lyr`.** Added gap-fill
  branches (precedence unchanged).
- **Attribution: journey last-touch/touchpoints were re-recorded from stale,
  never-expiring attribution every cold launch**, rolling the 90-day expiry forward and
  inflating `touchpoint_count`. The init-time touch is recorded only when the attribution is
  genuinely new (capture-time gate), carrying the real timestamp.
- **Attribution: `oppref` was missing from `AttributionData.CodingKeys`** — captured
  then lost on relaunch. Added (plus a new `dclid` field).
- **Attribution: `dclid` and other params were whitelisted but never assigned.**
  `dclid` is now captured (ingest supports it); the truly-unused whitelist entries
  (`irclickid`, `fb_click_id`, `fb_action_ids`, `fb_action_types`, `click_id`) were removed.
- **Network: Apple Search Ads fetch had no retry/timeout and blocked init.** Now
  bounded at 10s, retries Apple's documented transient 404 up to 3×, and runs detached so it
  no longer gates `initialized` (which was pushing events past the 50-cap pre-init queue).
- **Network: `429`/`408` were treated as permanent.** They're now retried honoring
  `Retry-After` without counting against the failure/dead-letter budget.
- **Network: the `identify()` web-attribution lookup had no request timeout**
  (inherited 60s). Set to 10s (matching the deferred path).
- **Queue: the dead-letter store was write-only.** Retry-exhausted events are now
  replayed once on the next launch.
- **Queue: queue init overwrote concurrently-enqueued events with the persisted
  snapshot.** Now merges (persisted-first) instead of assigning.
- **Queue: `updateConfig` ignored its argument.** It now applies the new config.
- **Lifecycle: `appWillResignActive` could end the NEXT background task mid-flush.**
  The task id is captured locally and exactly that id is ended (matches the terminate path).

### Notes
- **Unchanged by design:** anonymous events still send `userId = visitorId`
  (`DatalyrHTTPClient.transformForServerAPI`) — a shared server-side contract the web→app
  lyr bridge may depend on. Left as-is.

## [2.1.6] - 2026-06-03

End-to-end review pass. Unblocks the build on current Xcode, restores a green test
suite (69 tests), and fixes verified attribution-loss and event-delivery bugs.

### Fixed
- **Build no longer fails to compile on Xcode 26 / Swift 6.2.** A long mixed-type `??`
  chain in `getAttributionSummary()` tripped the type-checker ("unable to type-check in
  reasonable time"). Rewritten as an explicit, identical-precedence `if`/`else` ladder.
- **Google iOS click-ids (`gbraid`/`wbraid`) were dropped from every deep link.** They
  were parsed into `ATTRIBUTION_PARAMS` and read by `getRevenueCatAttributes()` but never
  assigned in `processAttributionParameters` — so Google App-campaign attribution (gclid is
  frequently absent in-app under ATT/ITP) was lost. Now captured.
- **`alias()` wrote no identity links.** It emitted event name `alias` (not `$alias`) with
  snake_case `previous_id`/`user_id`, but the server matches only `$alias` and
  reads camelCase `previousId`/`userId` — so every alias-based identity merge was silently
  dropped. Now emits `$alias` with both casings (matches the
  Node/RN SDKs). `identify()` was unaffected and already linked correctly.
- **Server-track wire-contract fixes** (the default `useServerTracking=true` path sends a
  Segment-shaped body via `transformForServerAPI`):
  - **`session_id` now travels in `context`**, where the ingest server-track handler reads
    it. It was sent in `properties`, so ingest discarded the SDK's 30-min session and
    synthesized its own hour-bucketed session id for every iOS event.
  - **Web→app bridge now emits `_fbp`/`_fbc`** (the Meta cookie names the server
    reads) alongside the bare `fbp`/`fbc`. Only the bare keys were sent, so recovered web touches contributed no
    fbp/fbc to Meta CAPI, lowering match quality.
  - Fixed the hardcoded stale library `version` in the server payload context (`2.1.1` →
    `2.1.6`) and the `User-Agent` header (`@datalyr/swift/2.0.2` → `2.1.6`); `sdk_version`
    in event_data was already correct.
  - **`att_status` now serializes as a number, not a string.** It's a `UInt`, which Swift's
    `as? Int` cast does not match, so the JSON sanitizer fell through to a string conversion
    and shipped `"0"`/`"3"`.
- **Periodic flush + session-timeout timers never fired.** They were `Timer.scheduledTimer`
  registered on a cooperative-pool thread with no run loop. The flush safety-net is now a
  `DispatchSourceTimer` (fires without a run loop).
- **`flush()` drained only one batch.** A backlog larger than `batchSize` (10) left the rest
  queued. `flush()`/processing now loops until the queue is empty or a batch makes no forward
  progress (so a transient outage doesn't busy-loop).
- **Offline detection was dead.** `setOnlineStatus` had no caller, so the queue never knew it
  was offline and burned the retry budget toward dead-letter during outages. Now driven by
  `NWPathMonitor`.
- **`session_id` divergence.** After a `reset()` or a 30-minute foreground timeout, event
  payloads carried the new session id while `session_start`/`session_end` and the pageview
  `session_id` enrichment kept emitting the stale init-time id. The auto-events session id is
  now synced to the SDK's on both paths.
- **Background-task lifecycle.** The resign-active flush leaked its `beginBackgroundTask`
  assertion until foreground/expiration; it now ends immediately after the flush. The
  terminate flush now runs inside a background-task scope so it gets the OS time budget.

- **SKAdNetwork conversion-value schema rebuilt (was silently dropping purchases).** The old
  templates assigned bits 6 & 7, which overflow the 6-bit (0–63) fine value and clamp to 63 — so
  low-value events (`signup`/`view_item`) reported a *higher* value than `purchase` (max 15). Since
  SKAN only revises the value **upward**, a signup-then-purchase user locked at 63 and the purchase
  + revenue were never recorded. Rewritten to Apple's recommended **mixed model**:
  `fineValue = (funnelRank << 3) | revenueTier` (3 bits funnel rank, down-funnel = higher; 3 bits
  revenue tier), so values fit 0–63 and `purchase` always outranks `signup`. **Coordinated release:**
  your SKAN dashboard schema must be updated to the new value→meaning mapping. Confirm the event→rank order matches your LTV model.

## [2.1.5] - 2026-05-31

### Changed
- **Web→app email attribution now emits the canonical `$web_attribution_matched` event** (with `match_method: "email"`) instead of the separate `$web_attribution_merged`. The email/`identify()` match path and the IP/deferred match path now fire the same event name, distinguished by `match_method` (`"email"` vs `"ip"`), so the server-side attribution bridges (Meta CAPI recovery, trackable-link `lyr`) recover web attribution for webhook conversions from email matches too. No API changes.

## [1.4.0] - 2026-03

### Removed
- **Meta (Facebook) SDK** - Removed FBSDKCoreKit dependency and all client-side Meta integration code
- **TikTok Business SDK** - Removed TikTokBusinessSDK dependency and all client-side TikTok integration code
- Removed `metaAppId`, `metaClientToken`, `tiktokAppId`, `tiktokEventsAppId`, `tiktokAccessToken` config properties
- Removed all client-side event forwarding to Meta/TikTok (purchase, add_to_cart, etc.)
- Removed deferred deep linking via Meta SDK (`AppLinkUtility.fetchDeferredAppLink`)
- Removed `MetaIntegration.swift`, `TikTokIntegration.swift`, `DatalyrObjCExceptionCatcher`
- Removed `metaEventFailed`/`tiktokEventFailed` error types

### Changed
- Conversion event routing to Meta (CAPI), TikTok (Events API), and Google Ads is now handled entirely server-side via the Datalyr postback system
- IDFA/ATT helpers now use native Apple frameworks directly (ASIdentifierManager, ATTrackingManager) instead of routing through Meta SDK
- Web-to-app attribution is handled via prelanders and IP-based deferred matching

### Migration from v1.3.x
Remove Meta/TikTok config properties from your `DatalyrConfig` initializer:
```swift
// Before (v1.3.x)
let config = DatalyrConfig(
    apiKey: "dk_...",
    metaAppId: "1234567890",          // REMOVE
    metaClientToken: "abc123",        // REMOVE
    enableMetaAttribution: true,      // REMOVE
    forwardEventsToMeta: true,        // REMOVE
    tiktokAppId: "7123456789",        // REMOVE
    tiktokEventsAppId: "...",         // REMOVE
    tiktokAccessToken: "...",         // REMOVE
    enableTikTokAttribution: true,    // REMOVE
    forwardEventsToTikTok: true       // REMOVE
)

// After (v1.4.0)
let config = DatalyrConfig(
    apiKey: "dk_..."
)
```
No other code changes needed. All tracking methods (`trackPurchase`, `trackAddToCart`, etc.) work the same — events are now routed to ad platforms server-side via your Datalyr postback rules.

You can also remove from your Info.plist:
- `FacebookAppID`, `FacebookClientToken`, `FacebookDisplayName`
- `LSApplicationQueriesSchemes` entries for `tiktok`, `snssdk1180`, `snssdk1233`

## [1.3.0] - 2026-01

### Added
- **AdAttributionKit Support** (iOS 17.4+) - Unified bridge for Apple's new attribution framework
- **IDFA Client-Side Capture** - Automatic IDFA capture when ATT authorized for improved ad platform match quality
- `getIDFA()` and `getAdvertiserData()` public methods
- iOS 18.4+ feature detection (geo-level postbacks, overlapping windows, development postbacks)
- `AdAttributionKitBridge.swift` for unified attribution across SKAdNetwork and AdAttributionKit
- Thread safety tests for event queue and HTTP client
- Attribution tests for AdAttributionKit framework detection

### Changed
- Event payloads now include `advertiser_data` with IDFA and ATT status when authorized
- `updateTrackingAuthorization()` now auto-captures IDFA when ATT authorized
- Improved Privacy Manifest with device ID and product interaction declarations

### Fixed
- Thread safety improvements in DatalyrEventQueue and DatalyrHTTPClient

## [1.2.0] - 2025-01

### Added
- Apple Search Ads attribution via AdServices framework (iOS 14.3+)
- `getAppleSearchAdsAttribution()` method to access ASA data
- Automatic `asa_*` fields in all event payloads for ASA attribution
- `tiktokEventsAppId` configuration for separate Events API App ID
- Modern TikTok SDK methods: `logViewContent`, `logInitiateCheckout`, `logCompleteRegistration`, `logSearch`, `logLead`, `logAddPaymentInfo`, `logout`
- Apple Search Ads status in `getPlatformIntegrationStatus()`

### Changed
- Updated TikTok SDK to use modern `trackTTEvent()` API with `TikTokBaseEvent`
- TikTok initialization now requires both `tiktokAppId` and `tiktokEventsAppId`
- Improved TikTok user identification using `identify(withExternalID:externalUserName:phoneNumber:email:)`

### Fixed
- TikTok SDK initialization bug (was using same value for both appId and tiktokAppId)
- Removed unsupported `externalId` parameter from Meta `setUserData()` method

### Removed
- Duplicate `DatalyrSwift.podspec` (consolidated to `DatalyrSDK.podspec`)
- Test apps and examples (DatalyrTestApp/, test-app/, examples/)
- INSTALL.md (merged into README.md)

## [1.1.0] - 2025-01

### Added
- Meta (Facebook) SDK integration with deferred deep linking
- TikTok Business SDK integration
- Platform integration manager for unified SDK control
- User identification forwarding to Meta/TikTok for Advanced Matching
- `getPlatformIntegrationStatus()` method
- `getDeferredAttributionData()` method
- Persistent anonymous ID for cross-session identity resolution
- App Tracking Transparency (ATT) integration

### Changed
- E-commerce events now forward to Meta and TikTok automatically
- Improved attribution tracking with platform-specific click IDs

## [1.0.0] - 2024-12

### Added
- Initial release
- Server-side event tracking with API key authentication
- SKAdNetwork support with conversion value templates
- Attribution tracking (UTM, click IDs, deep links)
- Offline event queue with automatic retry
- Session management with 30-minute timeout
- SwiftUI and UIKit support
- Swift Package Manager and CocoaPods distribution
