# Changelog

All notable changes to this project will be documented in this file.

## [2.6.0] - 2026-12-31

More installs are tied to their ad when the first try gets no answer. No public function was removed or changed, and there is no new setting. Read the upgrade notes below.

### Added
- If the server asks for it when the install lookup finds no match, the SDK makes one extra request to DATALYR over IPv4, used to match an install to its ad tap. It follows the workspace's install-matching setting. `initialize()` does not wait for it. `$attribution_match` waits a few seconds at most, and is sent with or without the answer. If the app crashes or is force-quit in those seconds, that event is lost.

### Changed
- `ipEchoHost` is no longer used and is marked as deprecated. Setting it has no effect.
- The install lookup always sends the time of the install.
- `$attribution_match` names the system version, phone model, time zone and language in the same form as the install lookup. Its `locale` is now the phone's first language (`de-DE`), not the app's own locale (`en_DE`). Other events stay as they were.

### Fixed
- The install lookup is asked again while the app is open when it got no usable answer: when the network comes back, or when the app comes to the front. Only in the first hour after install, at least 30 seconds apart, at most 6 requests. The last of the 3 tries is kept for a later launch. `initialize()` does not wait for it.
- On iOS 15 and later, a lookup that never left the phone because it had no network no longer counts as one of the 3 tries. Only the first one of each launch is reported.
- A match is saved before the lookup is marked as done, so closing the app at that moment no longer loses it. If it is sent twice, both copies carry the same event id, and so do both copies of its `$attribution_match`.
- `reset()` while the lookup is under way no longer drops a match. If a user was signed in, every outcome, a match or not, is sent under the ids that asked, and nothing of it reaches the next user. If nobody was signed in, it is sent under the new ids.
- After `reset()` the lookup is not asked again if an earlier request may have reached the server. Only a yes or no is kept for this, no id.
- `$asa_attribution` is no longer sent as the next user's when Apple answers after a signed-in user has left.
- `$asa_attribution` is sent by the next launch if the app was closed after Apple answered and before the event was saved.

### Upgrade notes
- Set the new version, build the app again and release it. With CocoaPods, install from the Git tag (see the [README](README.md)): CocoaPods' own list stops at 2.3.0.
- Remove `ipEchoHost` if you set it.
- Check reports and filters that use `locale` of `$attribution_match`: its form changed.
- Test before you release: a first install, sign-in, sign-out and a purchase.
- Coming from an older version: also read [2.5.0](#250---2026-12-23) (types of event properties, privacy manifest), [2.3.0](#230---2026-11-25) (`useServerTracking: false`) and [2.2.0](#220---2026-10-30) (who counts as an install). Before 2.2.0, read every entry marked in bold.

### Known limits
- With the phone's storage full at sign-out and the app then closed, the next launch can ask the install lookup for the next user.
- If the app crashes or is force-quit in the few seconds it waits for the extra request, that `$attribution_match` is lost.

## [2.5.1] - 2026-12-29

No public function was removed or changed.

### Fixed
- After a failed send, waiting events could stay on the phone until the next event or flush (10 seconds by default) instead of going out when the wait was over. No event was lost.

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

All new options are off by default.

### Added
- `DatalyrConfig.ipEchoHost`: reserved for a server feature that is not ready. Leave it unset.
- `appAccountToken()`: an id you can pass as StoreKit 2's `appAccountToken`. It is nil before `initialize()` and changes on `reset()`.

## [2.3.0] - 2026-11-25

### Fixed
- `initialize()` no longer waits for the first events to be sent. They are saved before it returns and sent right after, so `datalyrDidInitialize` fires before they arrive. It still waits for the install lookup, 10 seconds at most, on the first launch, and on up to 3 launches in the first 7 days if that failed.
- `initializeWithSKAdNetwork` and `configureWithSKAdNetwork` keep every field of your config. **Check your config:** `useServerTracking: false` now works there too, and sends events to your own `endpoint`. Remove it if you send to DATALYR.
- The conversion value functions of `AdAttributionKitBridge` never lower a value that was already sent.
- Error messages print only when `debug` is on, except configuration mistakes found at `initialize()`.
- Tracking an event no longer waits for the main thread. Apps that blocked the main thread while waiting for the SDK could hang.

### Changed
- Events are kept and sent again after a server error, a timeout or a lost connection, with growing pauses and the same event id. After 10 failed attempts an event is set aside and tried again at a later launch.
- Any 2xx answer counts as delivered.
- Events refused with 401, 403 or 404 are tried for 10 minutes and then dropped. Events refused with another 4xx, except 408 and 429, are dropped at once. Both are counted.
- `datalyrDidFailToSendEvent` also fires for dropped events. Do not track the event again from there: it would be refused again.
- The install lookup sends the anonymous id. If it gets no answer, `$attribution_match` says why (`reason: request_failed`). After a timeout it is tried once more in the background.

### Added
- `QueueStats.droppedEvents` and `droppedEventsByReason`.

### Deprecated
- `getDeferredAttributionData()` and `getLastError()`: both always return nil.

## [2.2.0] - 2026-10-30

### Changed
- A person who already used your app before you added the SDK is no longer counted as an install. Their first launch sends `$sdk_first_launch_existing` instead of `app_install`, without ad data.
- `app_install` carries `install_type` (`new`, `reinstall` or `unknown`) and `detection_method`.

### Added
- `DatalyrConfig(existingUserHint:)`: tell the SDK that the person already used your app. Use it if the SDK starts only after consent or sign-in.
- The privacy manifest declares the use of file dates. Only an age range is sent, never a date.

## [2.1.19] - 2026-10-29

### Added
- `identify(_:properties:provisional:)`: use `provisional: true` for a guest or device id from before sign-in. It never replaces a signed-in user, and events sent meanwhile carry `$provisional_user_id`.
- `syncRevenueCatAttributes(_:)` and `syncSuperwallAttributes(_:)`: call your code whenever the attributes for these services change. On sign-in and sign-out, call RevenueCat or Superwall first and DATALYR after that.

### Fixed
- An attribution answer that arrives after `reset()` is dropped, so it cannot reach the next user.
- `reset()` no longer waits for events to be sent.
- An install is no longer matched with its own events.

## [2.1.18] - 2026-10-13

### Added
- The install lookup sends the tracking permission (`att_status`). If it was declined without permission, it runs again when the user allows tracking.

### Changed
- If the lookup is not possible without permission, it no longer uses up an attempt.
- The tracking permission is read again whenever the app becomes active.
- Device details are sent as `device_context` (before: `fingerprint`). With your own endpoint, `fingerprintData` is still sent too.

### Fixed
- `alart`, `idfa` and `att_status` in one event always agree.

## [2.1.17] - 2026-10-11

### Added
- Click ids from links: `li_fat_id` (LinkedIn), `sclid` (Snapchat), `aleid` and `alart` (AppLovin). `alart` is sent only when tracking is allowed, and only with installs and opened links.
- The privacy manifest declares the user id (linked, used for tracking). **Check your App Store privacy answers.**

### Changed
- `li_click_id` is no longer read or sent. `AttributionData.liClickId` is deprecated; use `liFatId`.

### Fixed
- A link with only a click id now counts as a touch.
- Empty values in links are ignored.

## [2.1.16] - 2026-09-03

### Fixed
- The App Store refused apps because the privacy manifest named no tracking domain. It now names `tracking.datalyr.com`.

## [2.1.15] - 2026-09-03

### Added
- On iOS 17.4 and later, conversion values also go to AdAttributionKit. Re-engagement values need iOS 18: on iOS 17.4 to 17.x, `updateReengagementConversionValue` now throws `unsupportedIOSVersion`.

### Fixed
- The privacy manifest no longer lists the hosts for events as tracking domains. iOS blocked events there until the user allowed tracking.
- The CocoaPods package holds the privacy manifest.
- Apple Search Ads data is kept, and sent as `$asa_attribution` if it arrives after `app_install`.
- Events the server refuses for good are no longer sent again at every launch.
- SKAdNetwork registration is tried again if it failed.
- `datalyrDidUpdateConversionValue` and `datalyrDidFailToSendEvent` are called.
- `getSuperwallAttributes()` and `getRevenueCatAttributes()` return the right `datalyr_id`.
- The package builds on a Mac.

## [2.1.14] - 2026-08-25

### Added
- An install can be matched with a click up to 7 days old. The lookup sends the iOS version, model, language and time zone for this.
- Campaign, ad set and ad ids, `placement` and `site_source_name` are kept with the install and passed to Superwall and RevenueCat.
- `$attribution_match` is sent for every lookup, matched or not, with the reason.

## [2.1.13] - 2026-08-04

### Fixed
- The install lookup is tried again at later launches if the first launch had no connection.

## [2.1.12] - 2026-08-01

### Added
- `bindProviderIdentity(namespace:providerUserId:)`: links the user id of RevenueCat or Superwall to the person.

### Fixed
- The RevenueCat attribute is named `datalyr_id` (before: `$datalyrId`, which RevenueCat dropped).

## [2.1.11] - 2026-07-25

### Fixed
- A web attribution lookup that failed is tried again at the next `identify()`.

## [2.1.10] - 2026-07-25

### Fixed
- `identify()` with the same user and properties sends no second event.

## [2.1.9] - 2026-07-25

### Added
- Every event carries click ids and UTMs, not only `app_install`. Your own properties win.

### Fixed
- Attribution properties have the names the server reads, such as `utm_source` (before: `utmSource`).
- A web match without ad data is no longer recorded.
- An SKAdNetwork value counts as sent only after iOS accepts it.

## [2.1.8] - 2026-07-12

### Changed
- The privacy manifest declares tracking and the data the SDK sends: device id, email, phone number, purchases, coarse location and product interaction, all linked and used for tracking. **Check your App Store privacy answers.**

### Added
- `event_id` in the properties of an event sets its id. Use it so that an event sent twice counts once.
- Opening the app through a link with ad data sends `$deep_link`.

### Fixed
- `identify()` also reads `phoneNumber`.
- Event names with spaces are sent with `_` instead of dropped.
- `app_install` is not lost if the app closes during the first launch.
- An event tracked while the SDK starts is not lost.
- `reset()` clears the earlier user's touches.
- The queue holds 1,000 events (before: 100). When it is full, purchases and installs are kept longest.
- Sending many events at once slows down instead of dropping some.
- Calling `initialize()` twice at once starts the SDK once.

## [2.1.7] - 2026-06-10

### Fixed
- `track()` and `identify()` could crash the app when a property was a `Date`, `URL` or `UUID`.
- The SKAdNetwork conversion value no longer falls back to 0 at each launch, never goes down, and reads whole-number amounts.
- Sessions end after 30 minutes without activity.
- Links, `identify()` and `alias()` before the end of `initialize()` are kept.
- `reset()` gives the phone a new anonymous id, so two people on one phone stay separate.
- `alias()` without `previousId` uses the id of the earlier events.
- `gbraid`, `wbraid`, `dclid` and `oppref` from links are kept.
- The Apple Search Ads request no longer delays the start and is tried again.
- 429 and 408 answers are tried again.
- Events set aside are sent again at the next launch.

## [2.1.6] - 2026-06-03

### Fixed
- The SDK compiles with Xcode 26.
- `gbraid` and `wbraid` are read from links.
- `alias()` links the two ids. The event is now `$alias` (before: `alias`, which the server did not recognize).
- The session id and Meta's `_fbp` and `_fbc` reach the server, and `att_status` is a number.
- `flush()` sends the whole queue, also on a timer, and the SDK notices when the phone is offline.

### Changed
- SKAdNetwork conversion values have a new scheme: a purchase now always ranks above a sign-up. **Update the scheme in your ad platforms:** value = funnel step × 8 + revenue step. Both steps run from 0 to 7; see `ConversionValueEncoder.swift`.

## [2.1.5] - 2026-05-31

### Changed
- A web match by email is sent as `$web_attribution_matched` with `match_method: "email"` (before: `$web_attribution_merged`).

## [1.4.0] - 2026-03

### Removed
- The Meta and TikTok SDKs. DATALYR sends conversions to ad platforms from its server. Remove `metaAppId`, `metaClientToken`, `enableMetaAttribution`, `forwardEventsToMeta`, `tiktokAppId`, `tiktokEventsAppId`, `tiktokAccessToken`, `enableTikTokAttribution` and `forwardEventsToTikTok` from your `DatalyrConfig`, and `FacebookAppID`, `FacebookClientToken` and `FacebookDisplayName` from your Info.plist.

## [1.3.0] - 2026-01

### Added
- AdAttributionKit on iOS 17.4 and later.
- `getIDFA()` and `getAdvertiserData()`. The advertising id is read only when tracking is allowed.

## [1.2.0] - 2025-01

### Added
- Apple Search Ads attribution on iOS 14.3 and later, and `getAppleSearchAdsAttribution()`.

## [1.1.0] - 2025-01

### Added
- App Tracking Transparency, an anonymous id that stays with the install, and `getPlatformIntegrationStatus()`.

## [1.0.0] - 2024-12

First release.
