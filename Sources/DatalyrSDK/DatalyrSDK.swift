import Foundation
import StoreKit
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif

// MARK: - Main SDK Class

/// Main Datalyr SDK class providing analytics tracking functionality
public class DatalyrSDK {
    
    // MARK: - Singleton
    
    /// Shared singleton instance
    public static let shared = DatalyrSDK()
    
    // MARK: - Public Properties

    /// Delegate for receiving SDK callbacks (errors, attribution, conversion updates)
    public weak var delegate: DatalyrSDKDelegate?

    // MARK: - Private Properties

    @Locked private var initialized = false
    /// Claimed (under preInitLock) at the very start of initialize() so a concurrent/re-entrant
    /// initialize() returns early instead of running the whole async setup twice. `initialized`
    /// itself isn't set until the end of init, so it can't be the double-entry gate.
    private var initializing = false
    /// Events that arrived before initialize() completed. Flushed once init finishes.
    private var preInitQueue: [(eventName: String, eventData: EventData?)] = []
    /// identify()/alias() calls that arrived before init. Replayed after init,
    /// before regular pre-init events, so the identity is set first.
    private var preInitIdentityQueue: [PreInitIdentityCall] = []
    /// Deep-link URLs that arrived before init. Replayed before checkAndTrackInstall()
    /// so the install event can carry the launch deep link's params.
    private var preInitDeepLinkQueue: [URL] = []
    private let preInitLock = NSLock()
    private static let preInitQueueMax = 50

    /// A pre-init identify/alias call, buffered until initialize() completes.
    enum PreInitIdentityCall {
        case identify(userId: String, properties: UserProperties?, provisional: Bool)
        case alias(newUserId: String, previousId: String?)
    }
    @Locked internal var config: DatalyrConfig?
    @Locked private var httpClient: DatalyrHTTPClient?
    @Locked private var eventQueue: DatalyrEventQueue?
    // internal (not private) so DatalyrSDK+Public.handleDeepLink can reach the real parser.
    @Locked var attributionManager: AttributionManager?
    /// How this device's first SDK launch was classified (nil once the install was tracked).
    @Locked var installClassification: InstallClassification?
    /// This device's first SDK launch was an existing user's (persisted): no Search Ads data on its events.
    @Locked private var existingUserInstall = false
    @Locked private var autoEventsManager: AutoEventsManager?
    
    // Session and user data
    @Locked private var visitorId: String = ""
    @Locked private var anonymousId: String = ""  // Persistent anonymous identifier
    @Locked private var sessionId: String = ""
    // Current user, behind identityStateLock: every track() (any thread) reads it, and
    // identify/alias/reset write it. `_currentUserIsProvisional` is true while the user id
    // is the app's own pre-login id, set by `identify(_:properties:provisional: true)`;
    // every event sent then carries `$provisional_user_id: true`.
    private let identityStateLock = NSLock()
    private var _currentUserId: String?
    private var _currentUserIsProvisional = false
    private var currentUserId: String? { identityStateLock.withLock { _currentUserId } }
    private var currentUserIsProvisional: Bool { identityStateLock.withLock { _currentUserIsProvisional } }
    /// One consistent read of (user id, provisional).
    private var currentUserSnapshot: (id: String?, provisional: Bool) {
        identityStateLock.withLock { (_currentUserId, _currentUserIsProvisional) }
    }
    /// Bumped by every reset (incl. the account-switch reset inside identify). Async work
    /// started for one identity (the identify(email) web lookup) checks it before applying
    /// its result, so a reply that lands after a logout/switch is dropped.
    private var _identityGeneration = 0
    private var identityGeneration: Int { identityStateLock.withLock { _identityGeneration } }
    /// The resets among them that signed a user out (a pre-login id is not a signed-in user).
    private var _signedInResets = 0

    /// The ids and the user that an event goes out under.
    private struct EventIdentity {
        let visitorId: String
        let anonymousId: String
        let sessionId: String
        let userId: String?
        let provisional: Bool
        let userProperties: UserProperties
        /// `_signedInResets` at that moment.
        let signedInResets: Int
    }

    /// Who asked the install lookup, and what the request said about the phone.
    private struct LookupAsk {
        struct Device {
            let osVersion: String
            let model: String
            let timezone: String
            let language: String?

            /// The same values in the same form, for the event about that lookup.
            var eventProperties: EventData {
                var properties: EventData = ["os_version": osVersion, "device_model": model, "timezone": timezone]
                if let language = language, !language.isEmpty { properties["locale"] = language }
                return properties
            }
        }
        let identity: EventIdentity
        let device: Device
    }

    /// Everything at one moment: reset() changes the ids and the user under the same lock.
    private var currentIdentity: EventIdentity {
        identityStateLock.withLock {
            EventIdentity(visitorId: visitorId, anonymousId: anonymousId, sessionId: sessionId,
                          userId: _currentUserId, provisional: _currentUserIsProvisional,
                          userProperties: userProperties, signedInResets: _signedInResets)
        }
    }
    private func setCurrentUser(_ id: String?, provisional: Bool) {
        identityStateLock.withLock {
            _currentUserId = id
            _currentUserIsProvisional = id != nil && provisional
        }
    }
    /// Serialises identify / alias / reset. DatalyrSDK is not an actor, and each of them
    /// suspends on storage; without this an identify(guest, provisional) that passed the
    /// "no signed-in user" check could overwrite an identify(account) that ran while it
    /// was suspended, and a reset could rotate ids under a half-built $identify.
    private let identityMutex = AsyncMutex()
    @Locked private var userProperties: UserProperties = [:]

    /// Handlers registered with syncRevenueCatAttributes / syncSuperwallAttributes. One
    /// of each; a new registration replaces the previous handler.
    private let attributeSyncLock = NSLock()
    private var revenueCatSyncHandler: (([String: String]) -> Void)?
    private var superwallSyncHandler: (([String: String]) -> Void)?
    
    // SKAdNetwork conversion value encoder
    @Locked private var conversionEncoder: ConversionValueEncoder?
    // Once-per-process guard for the missing-skadTemplate warning.
    @Locked private var warnedMissingSkadTemplate = false

    // Platform integrations (Apple Search Ads, IDFA/ATT)
    @Locked private var platformIntegrationManager: PlatformIntegrationManager?
    /// `$asa_attribution` was built in this launch. Changed only under identityMutex.
    @Locked private var searchAdsFollowUpSent = false

    // Cached advertiser data (IDFA, ATT status) — refreshed on ATT change, before each
    // deferred lookup, and whenever the app becomes active. Written from the ATT callback,
    // the foreground notification and the lookup while every track() reads it, so access
    // goes through a lock; readers take one snapshot and use only that.
    private let advertiserDataLock = NSLock()
    private var _cachedAdvertiserData: [String: Any]?
    private var cachedAdvertiserData: [String: Any]? {
        get { advertiserDataLock.withLock { _cachedAdvertiserData } }
        set { advertiserDataLock.withLock { _cachedAdvertiserData = newValue } }
    }

    /// Single-flight guard + ATT-transition tracking for the deferred web→app lookup.
    internal let deferredLookupCoordinator = DeferredLookupCoordinator()
    /// Set by a first-hour lookup timeout; consumed by startOwedTimeoutRetry(). Under preInitLock.
    private var owesTimeoutRetry = false

    /// Asking a failed lookup again while the app is open. In memory: a new launch asks anyway.
    private struct AskAgainState {
        /// The last request got no usable answer.
        var lastFailed = false
        var lastRequestAt: Date?
        /// Only the first request without a network is reported per launch.
        var reportedOffline = false
    }
    @Locked private var askAgain = AskAgainState()
    internal let networkReturn = NetworkReturn()
    /// Seconds between two requests when a failed lookup is asked again. Tests shorten it.
    internal var askAgainGap: TimeInterval = 30
    /// Whether a lookup's request had begun to leave the phone. Replaceable in tests.
    internal var lookupRequestStarted: (LookupRequest) -> Bool? = { $0.started }
    /// The request for the IPv4 note. nil: this platform makes none. Replaceable in tests.
    internal var requestIPv4Note: IPv4Note.Request? = IPv4Note.platformRequest
    /// Background time for the wait for the IPv4 note. nil where there is none to ask for: on a
    /// Mac and in an app extension. Replaceable in tests.
    internal var noteBackgroundTime: (_ onExpiry: @escaping () -> Void) -> BackgroundTime? = { onExpiry in
        #if canImport(UIKit)
        guard Bundle.main.bundleURL.pathExtension != "appex" else { return nil }
        return DatalyrSDK.backgroundTime(named: "datalyr.ipv4.note", onExpiry: onExpiry)
        #else
        return nil
        #endif
    }

    /// Internal (not private) so tests can drive an isolated instance; apps use `shared`.
    internal init() {
        setupNotificationObservers()
    }
    
    deinit {
        cleanup()
    }
    
    // MARK: - Public API
    
    /// Initialize the Datalyr SDK
    /// - Parameter config: SDK configuration
    /// - Throws: Initialization errors
    public func initialize(config: DatalyrConfig) async throws {
        // Atomically claim initialization under preInitLock — guards against double-entry:
        // two concurrent initialize() calls both passing an unlocked `guard !initialized`
        // (which stays false until the very end of init) would run the whole async setup
        // twice → duplicate timers / AppState listeners / app_install. The `initializing`
        // latch is released by the defer below on any early throw/return so a failed init
        // (e.g. empty apiKey) can be legitimately retried.
        let alreadyClaimed: Bool = preInitLock.withLock {
            if initialized || initializing { return true }
            initializing = true
            return false
        }
        guard !alreadyClaimed else {
            debugLog("SDK already initialized (or initializing)")
            return
        }
        var initCompleted = false
        defer {
            if !initCompleted {
                preInitLock.withLock { self.initializing = false }
            }
        }

        debugLog("Initializing Datalyr SDK...", data: ["workspaceId": config.workspaceId])
        
        // Validate configuration
        guard !config.apiKey.isEmpty else {
            throw DatalyrError.invalidConfiguration("apiKey is required for Datalyr SDK v\(DatalyrVersion.current)")
        }
        
        // workspaceId is now optional (for backward compatibility)
        if config.workspaceId.isEmpty {
            debugLog("workspaceId not provided, using server-side tracking only")
        }
        
        // Store configuration
        self.config = config

        // Warn about options that are accepted and then ignored.
        //
        // Deprecating the stored properties does NOT warn a caller who passes them
        // to the initializer — Swift only warns on property *access* — so a
        // developer setting `respectDoNotTrack: true` would otherwise get silence
        // and assume it worked. This is the only signal that actually reaches them.
        Self.warnAboutIgnoredOptions(config)
        
        // Initialize HTTP client with server-side API
        let httpConfig = HTTPClientConfig(
            timeout: config.timeout,
            apiKey: config.apiKey,
            workspaceId: config.workspaceId.isEmpty ? nil : config.workspaceId,
            useServerTracking: config.useServerTracking,
            debug: config.debug
        )
        self.httpClient = DatalyrHTTPClient(endpoint: config.endpoint.isEmpty ? "https://ingest.datalyr.com/track" : config.endpoint, config: httpConfig)
        
        // Initialize event queue
        let queueConfig = QueueConfig(
            maxQueueSize: config.maxQueueSize,
            batchSize: config.batchSize,
            flushInterval: config.flushInterval,
            // maxRetries can raise the attempts before dead-letter, never lower them
            // below the floor that rides out a short outage.
            maxRetryCount: max(config.maxRetries, QueueConfig.minTransientAttempts),
            retryBaseDelay: config.retryDelay
        )
        self.eventQueue = DatalyrEventQueue(httpClient: httpClient!, config: queueConfig)
        // Surface retry-exhausted / evicted events to the host app's delegate
        // (datalyrDidFailToSendEvent previously had zero call sites).
        eventQueue?.onDeadLetter = { [weak self] event, error in
            self?.notifyDelegateOfError(.networkError(underlyingError: error), eventName: event.payload.eventName)
        }

        // Install vs existing user (2.2.0): decided before the SDK writes any id or marker
        // of its own, which would otherwise read as an earlier run of the app.
        self.installClassification = await resolveInstallClassification(config: config)
        let storedExistingUser = await DatalyrStorage.shared.getBool(StorageKeys.existingUserInstall) == true
        self.existingUserInstall = installClassification?.type == .existingUser || storedExistingUser

        // Initialize visitor ID, anonymous ID and session
        self.visitorId = await getOrCreateVisitorId()
        self.anonymousId = await getOrCreateAnonymousId()
        self.sessionId = await getOrCreateSessionId()
        
        // Load persisted user data
        await loadPersistedUserData()
        
        // Initialize attribution manager
        if config.enableAttribution {
            self.attributionManager = AttributionManager()
            await attributionManager?.initialize()
            // An existing user installed long ago: no web visit from the last days is
            // theirs, so the IP lookup would only risk pinning a stranger's click on them.
            if installClassification?.type == .existingUser {
                await attributionManager?.markExistingUserLaunch()
                attributionManager?.markDeferredLookupResolved()
            }
        }

        // Initialize journey tracking (for first-touch, last-touch, touchpoints)
        await JourneyManager.shared.initialize()

        // Record initial attribution to journey — but ONLY when it is genuinely NEW.
        // AttributionManager persists attribution forever (no TTL), so recording it
        // unconditionally on every cold launch appended a duplicate touchpoint with the same
        // old campaign and rolled the 90-day last-touch expiry forward each launch, making a
        // 2-year-old install campaign perpetually look like a fresh last-touch. Gate on the
        // attribution's capture-time vs the last recorded touch's capturedAt, and carry the
        // REAL capture timestamp into the touch instead of 0.
        if let attribution = attributionManager?.getAttributionData() {
            let capturedAt = attribution.attributionCapturedAt ?? 0
            let lastTouchCapturedAt = JourneyManager.shared.getLastTouch()?.capturedAt ?? 0
            // Fresh iff we have a capture-time and it is newer than the last recorded touch.
            // (capturedAt == 0 means legacy/unknown — treat as NOT new so we don't re-roll.)
            let isNewAttribution = capturedAt > 0 && capturedAt > lastTouchCapturedAt

            if attribution.hasJourneyAttribution && isNewAttribution {
                let touchAttribution = attribution.makeTouchAttribution(capturedAt: capturedAt)
                await JourneyManager.shared.recordAttribution(sessionId: sessionId, attribution: touchAttribution)
            }
        }

        // Initialize auto-events manager
        let autoConfig = config.autoEventConfig ?? AutoEventConfig()
        if config.enableAutoEvents {
            self.autoEventsManager = AutoEventsManager(
                trackingDelegate: self,
                config: autoConfig
            )
            await autoEventsManager?.initialize()
        }

        // Enable automatic UIViewController screen tracking if configured
        #if canImport(UIKit)
        if autoConfig.autoTrackScreenViews {
            DispatchQueue.main.async {
                DatalyrSDK.enableAutomaticScreenTracking()
            }
        }
        #endif
        
        // Initialize SKAdNetwork conversion encoder
        if let templateName = config.skadTemplate {
            let template: ConversionTemplate
            switch templateName.lowercased() {
            case "gaming":
                template = .gaming
            case "subscription":
                template = .subscription
            default:
                template = .ecommerce
            }

            self.conversionEncoder = ConversionValueEncoder(template: template)

            if config.debug {
                debugLog("SKAdNetwork encoder initialized with template: \(templateName)")
            }
        }

        // Initialize platform integrations (Apple Search Ads, IDFA/ATT)
        self.platformIntegrationManager = PlatformIntegrationManager()
        // Apple Search Ads answers asynchronously (detached fetch, 5–15s on first launch), so
        // app_install below usually goes out before asa_* exists. When the fetch lands after
        // the install was already sent, emit a follow-up `$asa_attribution` carrying the same
        // asa_* keys so the install can still be attributed server-side. Later events get
        // asa_* via the per-event merge; later launches load the persisted payload.
        platformIntegrationManager?.onAppleSearchAdsAttribution = { [weak self] attribution in
            Task { await self?.sendSearchAdsFollowUp(attribution) }
        }
        await platformIntegrationManager?.initialize(config: config)

        // Cache advertiser data (IDFA, ATT status) at init — refreshed on ATT change. This
        // also records the launch's baseline ATT status, so a later grant is seen as a change.
        refreshATTStatus()

        // From here to the end, events are saved to the queue and not sent inline, so a
        // reachable but hung or refusing endpoint (captive Wi-Fi, an ingest outage) cannot
        // hold initialize() for the session timeout. They are sent, in order, right after.
        eventQueue?.holdImmediateFlush()

        // Mark as initialized AND snapshot+clear the pre-init buffers in the SAME critical
        // section track()/identify()/alias() use. Otherwise a concurrent call that
        // read initialized==false could append AFTER the drain and be lost forever. Setting
        // the flag and clearing the queue atomically closes that window.
        let queued: [(eventName: String, eventData: EventData?)]
        let queuedIdentity: [PreInitIdentityCall]
        let queuedDeepLinks: [URL]
        (queued, queuedIdentity, queuedDeepLinks) = preInitLock.withLock {
            self.initialized = true
            self.initializing = false  // init completed; `initialized` is now the gate
            let events = preInitQueue
            let identity = preInitIdentityQueue
            let urls = preInitDeepLinkQueue
            preInitQueue = []
            preInitIdentityQueue = []
            preInitDeepLinkQueue = []
            return (events, identity, urls)
        }
        initCompleted = true  // suppress the defer's latch-release (init succeeded)

        // Replay pre-init deep links FIRST so app_install (below) can carry their params.
        if !queuedDeepLinks.isEmpty {
            debugLog("Replaying \(queuedDeepLinks.count) pre-init deep link(s)")
            for url in queuedDeepLinks {
                // also emit $deep_link for a buffered link — a re-engagement deep link that
                // arrived before init on an already-installed app gets NO app_install, so without
                // this its click-ids would only be persisted, never sent.
                let params = await attributionManager?.handleDeepLink(url) ?? [:]
                await fireDeepLinkEvent(params)
            }
        }

        // Replay pre-init identify/alias before regular events so identity is set.
        if !queuedIdentity.isEmpty {
            debugLog("Replaying \(queuedIdentity.count) pre-init identity call(s)")
            for call in queuedIdentity {
                switch call {
                case .identify(let userId, let properties, let provisional):
                    await identify(userId, properties: properties, provisional: provisional)
                case .alias(let newUserId, let previousId):
                    await alias(newUserId, previousId: previousId)
                }
            }
        }

        // Handlers registered before init were stored, not called: hand them the
        // attributes now that the ids and the persisted attribution are loaded.
        scheduleAttributeSync()

        if !queued.isEmpty {
            debugLog("Flushing \(queued.count) pre-init event(s)")
            for item in queued {
                await track(item.eventName, eventData: item.eventData)
            }
        }

        // Deferred web-to-app lookup, then app_install, then (background) the one retry of a
        // first-hour timeout. See runLaunchLookupAndInstall.
        _ = await runLaunchLookupAndInstall()

        // Register for attribution tracking (AdAttributionKit on iOS 17.4+, SKAdNetwork otherwise)
        await UnifiedAttributionTracker.shared.register()

        // Send what start-up saved, in the background.
        eventQueue?.releaseImmediateFlush()

        debugLog("Datalyr SDK initialized successfully", data: [
            "workspaceId": config.workspaceId,
            "visitorId": visitorId,
            "anonymousId": anonymousId,
            "sessionId": sessionId
        ])

        // Notify delegate
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.datalyrDidInitialize()
        }
    }

    /// Apple's Search Ads answer came after `app_install` was sent: send it as its own event.
    /// Once per launch, and with a fixed id, so one that is sent again is the same event.
    ///
    /// Once a signed-in user has left, never: the install was that user's, and the event would
    /// go out as the next one's. Decided and built under the identity lock, so no reset comes
    /// in between.
    internal func sendSearchAdsFollowUp(_ attribution: AppleSearchAdsAttribution) async {
        guard var data = AppleSearchAdsIntegration.toDictionary(attribution) else { return }
        let installAlreadySent = await DatalyrStorage.shared.getString("datalyr_app_install_tracked") != nil
        guard installAlreadySent else { return } // app_install carries asa_*, or it is owed after it
        // An existing user's Search Ads answer describes an install from long ago.
        if existingUserInstall { return }
        if let classification = installClassification {
            data.merge(classification.eventProperties) { current, _ in current }
        }
        await identityMutex.lock()
        var payload: EventPayload?
        if !searchAdsFollowUpSent, currentIdentity.signedInResets == 0,
           await DatalyrStorage.shared.getBool(StorageKeys.searchAdsEventDropped) != true {
            searchAdsFollowUpSent = true
            data["event_id"] = DeferredLookup.fixedEventId("$asa_attribution", anonymousId: currentIdentity.anonymousId)
            payload = await prepareEvent("$asa_attribution", eventData: data)
        }
        await identityMutex.unlock()
        guard let payload = payload else { return }
        await eventQueue?.enqueue(payload, onceSaved: {
            DatalyrStorage.shared.removeValueSync(StorageKeys.searchAdsEventOwed)
        })
    }

    /// `app_install` went out without Apple's answer, in this launch or an earlier one, and the
    /// answer is here now: the app may have been closed before the event was saved.
    private func sendOwedSearchAdsFollowUp() async {
        guard await DatalyrStorage.shared.getBool(StorageKeys.searchAdsEventOwed) == true,
              let attribution = platformIntegrationManager?.getAppleSearchAdsAttribution() else { return }
        await sendSearchAdsFollowUp(attribution)
    }

    // MARK: - Delegate Notification Helpers

    /// Notify delegate of a platform error on the main thread
    internal func notifyDelegateOfError(_ error: DatalyrPlatformError, eventName: String? = nil) {
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.datalyrDidFailToSendEvent(error, eventName: eventName)
        }
    }

    /// Notify delegate of conversion value update on the main thread
    internal func notifyDelegateOfConversionUpdate(fineValue: Int, coarseValue: String?) {
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.datalyrDidUpdateConversionValue(fineValue: fineValue, coarseValue: coarseValue)
        }
    }
    
    /// Track a custom event.
    ///
    /// Returns once the event is saved on the device; it is sent in the background. Call
    /// `flush()` to wait for sending.
    /// - Parameters:
    ///   - eventName: Name of the event
    ///   - eventData: Optional event properties
    public func track(_ eventName: String, eventData: EventData? = nil) async {
        // normalize once at entry (trim + spaces→underscores) so
        // track("Order Completed") records as "Order_Completed" instead of being dropped by
        // validateEventName — matching the RN/web fleet. Shadows the param so the pre-init
        // buffer stores (and later re-tracks) the normalized name; re-normalizing is idempotent.
        let eventName = normalizeEventName(eventName)
        // re-check `initialized` INSIDE preInitLock (mirror identify()). The old
        // `guard initialized` read the flag OUTSIDE the lock, racing initialize()'s atomic
        // drain: track() could see !initialized, then the drain empties preInitQueue + sets
        // initialized=true (both under this lock), then track() acquires the lock and appends
        // to the ALREADY-DRAINED buffer → the event is never sent. track() is the highest-volume
        // path and fires exactly at launch, so this raced most. identify/alias/routeDeepLink
        // already do this; track() was the one that didn't.
        let shouldBuffer: Bool = preInitLock.withLock {
            if !initialized {
                if preInitQueue.count < DatalyrSDK.preInitQueueMax {
                    debugLog("Queuing pre-init event: \(eventName)")
                    preInitQueue.append((eventName: eventName, eventData: eventData))
                } else {
                    errorLog("Pre-init event queue full, dropping event: \(eventName)")
                }
                return true
            }
            return false
        }
        if shouldBuffer { return }

        guard let payload = await prepareEvent(eventName, eventData: eventData) else { return }
        await eventQueue?.enqueue(payload)
    }

    /// Validate an (already normalized) event and build its payload, without enqueueing it.
    /// Split from track() so identify/alias can build `$identify`/`$alias` under the
    /// identity lock (capturing the ids, user and provisional flag of that moment) and
    /// enqueue after releasing it: a save to disk must not hold up a logout reset().
    /// `earlier` is the identity before a reset, for an event that still belongs to it.
    /// `replacing` wins over what the SDK puts in every event, and no log line shows it.
    private func prepareEvent(_ eventName: String, eventData: EventData?,
                              as earlier: EventIdentity? = nil,
                              replacing: EventData = [:]) async -> EventPayload? {
        guard validateEventName(eventName) else {
            errorLog("Invalid event name: \(eventName)")
            return nil
        }

        guard validateEventData(eventData) else {
            errorLog("Invalid event data provided")
            return nil
        }

        debugLog("Tracking event: \(eventName)", data: eventData)

        // last-activity is the session-timeout anchor. Bump the stored session
        // timestamp on every tracked event so refreshSessionIfNeeded measures time since the
        // last activity, not since session CREATION — otherwise a continuously-active user
        // gets their session rotated mid-engagement the moment they cross 30 min of age.
        await DatalyrStorage.shared.setDouble(StorageKeys.sessionTimestamp, value: Date().timeIntervalSince1970)

        let payload = await createEventPayload(eventName: eventName, eventData: eventData, as: earlier, replacing: replacing)
        #if DEBUG
        trackObserverForTesting?(eventName, eventData)
        payloadObserverForTesting?(payload)
        #endif
        return payload
    }

    /// The background send of a miss event that waits for the IPv4 note (nil when none was
    /// started). Guarded by preInitLock; tests await it. Declared in every build
    /// configuration: the deferred-lookup path assigns it in Release too.
    internal var ipv4NoteTask: Task<Void, Never>?

    #if DEBUG
    /// Test support: sees every event that reaches the queue.
    internal var trackObserverForTesting: ((String, EventData?) -> Void)?
    /// Test support: sees every built payload (enriched event data, user id).
    internal var payloadObserverForTesting: ((EventPayload) -> Void)?
    #endif
    
    /// Track a screen view
    /// - Parameters:
    ///   - screenName: Name of the screen
    ///   - properties: Optional screen properties
    public func screen(_ screenName: String, properties: EventData? = nil) async {
        // honour `AutoEventConfig.trackScreenViews`, which is documented as
        // "When false, all screen events are suppressed" (DatalyrTypes.swift). It was
        // only ever consulted by AutoEventsManager.recordScreenView, so setting it
        // false lost the session enrichment while still shipping every pageview —
        // the opposite of what the flag says.
        if let autoConfig = config?.autoEventConfig, autoConfig.trackScreenViews == false {
            debugLog("screen() suppressed — autoEventConfig.trackScreenViews is false")
            return
        }

        var screenData: EventData = ["screen": screenName]

        if let properties = properties {
            screenData.merge(properties) { (_, new) in new }
        }

        // Update session counters FIRST so enrichment has correct pageview count
        autoEventsManager?.recordScreenView(screenName)

        // Enrich with session data (pageview count, previous screen) if available
        if let enrichment = autoEventsManager?.getScreenViewEnrichment() {
            for (key, value) in enrichment where screenData[key] == nil {
                screenData[key] = value
            }
        }

        await track("pageview", eventData: screenData)
    }
    
    /// Identify a user
    /// - Parameters:
    ///   - userId: User identifier
    ///   - properties: Optional user properties
    ///   - provisional: `true` when `userId` is the app's own pre-login id (a guest/device
    ///     id the app assigns before sign-in), not a real account. A provisional id:
    ///     - is ignored while a real (non-provisional) user is identified, so an app that
    ///       re-sends its guest id on launch never overrides the signed-in account;
    ///     - is replaced by the real account id on sign-in WITHOUT the account-switch
    ///       reset (same person, same install), so the server can convert it once;
    ///     - marks every event sent while it is current with `$provisional_user_id: true`.
    ///     Persisted across launches (bound to this id); cleared by `reset()`.
    ///
    /// With RevenueCat / Superwall: on login call `Purchases.shared.logIn(userId)` /
    /// `Superwall.shared.identify(userId:)` FIRST, then this, so an account-switch push of
    /// the new `datalyr_id` lands on the new provider user.
    public func identify(_ userId: String, properties: UserProperties? = nil, provisional: Bool = false) async {
        // buffer pre-init identify (like track() does) instead of dropping it.
        // Apps commonly call identify(userId) at launch concurrently with initialize();
        // a hard return there lost the identity entirely (no $identify,
        // no web-attribution lookup) and every following event went out anonymous.
        let shouldBuffer: Bool = preInitLock.withLock {
            if !initialized {
                if preInitIdentityQueue.count < DatalyrSDK.preInitQueueMax {
                    debugLog("Queuing pre-init identify: \(userId)")
                    preInitIdentityQueue.append(.identify(userId: userId, properties: properties, provisional: provisional))
                } else {
                    errorLog("Pre-init identity queue full, dropping identify: \(userId)")
                }
                return true
            }
            return false
        }
        if shouldBuffer { return }

        await identityMutex.lock()
        let outcome = await identifyLocked(userId, properties: properties, provisional: provisional)
        await identityMutex.unlock()
        await finishIdentify(outcome)
    }

    /// What identifyLocked did, for the steps that run after the identity lock is released.
    private struct IdentifyOutcome {
        var didReset = false
        var emailForLookup: String?
        /// `$identify`, built under the lock; enqueued after it is released.
        var identifyPayload: EventPayload?
        /// identityGeneration when the lock was released: a reset after that makes the
        /// web-attribution answer belong to a previous identity.
        var generation = 0
    }

    /// identify() body. Caller holds identityMutex. Returns nil when the call was ignored.
    private func identifyLocked(_ userId: String, properties: UserProperties?, provisional: Bool) async -> IdentifyOutcome? {
        // A pre-login id never overrides a signed-in account (and never triggers the
        // account-switch reset below): apps commonly re-send their guest id on every launch.
        let current = currentUserSnapshot
        if provisional, current.id != nil, !current.provisional {
            debugLog("Ignoring provisional identify \(userId): a signed-in user is current")
            return nil
        }

        debugLog("Identifying user: \(userId)" + (provisional ? " (provisional)" : ""), data: properties)

        // An account switch is a privacy boundary even if the host app forgot
        // to call reset() during logout. Rotate all device/session identifiers
        // and clear prior-user attribution before linking the new account.
        // Not when the current user is provisional: provisional → real is the same
        // person signing in on the same install, and provisional →
        // provisional is the app replacing its own guest id.
        var outcome = IdentifyOutcome()
        if let existingUserId = current.id, existingUserId != userId, !current.provisional {
            await resetLocked()
            outcome.didReset = true
        }

        // ── Redundant-identify suppression ────────────────────────────────
        // identify() is host-app-driven and apps commonly call it on every
        // launch, screen or foreground. Emitting a $identify event and running
        // the web-attribution lookup EVERY time is pure waste: the identity is
        // unchanged, so the server learns nothing new.
        //
        // Identity key = visitorId | userId | [provisional|] sorted traits. Including the
        // visitor id means a rotation (reset/new install) re-emits correctly,
        // so identity links are never lost — only exact repeats are skipped.
        // The provisional marker is added only for provisional ids, so the key of a
        // regular identify is unchanged from earlier releases (no re-emit on upgrade).
        // In-memory and persisted user state below still updates on every call.
        let identityKey = Self.sha256Hex(
            "\(visitorId)|\(userId)|" + (provisional ? "provisional|" : "") + Self.stableTraitsString(properties)
        )
        let previousIdentityKey = await DatalyrStorage.shared.getString(StorageKeys.lastIdentityKey)
        let beforeUpdate = currentUserSnapshot
        let isRedundantIdentify = (previousIdentityKey == identityKey)
            && beforeUpdate.id == userId
            && beforeUpdate.provisional == provisional

        // Update current user
        setCurrentUser(userId, provisional: provisional)

        if let properties = properties {
            userProperties.merge(properties) { (_, new) in new }
        }

        // Persist user data
        await persistUserData()

        // Extract identity fields for advanced matching
        let email = properties?["email"] as? String
        // Accept camelCase `phoneNumber` too (mirror firstName/lastName below, and the RN
        // SDK which hoists phoneNumber→phone). Without this the phone advanced-matching
        // signal was lost on iOS whenever a caller passed the camelCase key.
        let phone = properties?["phone"] as? String ?? properties?["phoneNumber"] as? String
        let firstName = properties?["first_name"] as? String ?? properties?["firstName"] as? String
        let lastName = properties?["last_name"] as? String ?? properties?["lastName"] as? String

        // Track $identify event for identity resolution
        var identifyData: EventData = [
            "user_id": userId,
            "anonymous_id": anonymousId,
            "properties": properties ?? [:]
        ]
        // Include PII fields at root level for server-side identity resolution
        if let email = email { identifyData["email"] = email }
        if let phone = phone { identifyData["phone"] = phone }
        if let firstName = firstName { identifyData["first_name"] = firstName }
        if let lastName = lastName { identifyData["last_name"] = lastName }

        if isRedundantIdentify {
            debugLog("Skipping redundant identify (unchanged identity) for \(userId)")
        } else {
            await DatalyrStorage.shared.setString(StorageKeys.lastIdentityKey, value: identityKey)
            outcome.identifyPayload = await prepareEvent("$identify", eventData: identifyData)
        }

        outcome.emailForLookup = email ?? (userId.contains("@") ? userId : nil)
        outcome.generation = identityGeneration
        return outcome
    }

    /// The part of identify() that runs outside the identity lock: the web-attribution
    /// lookup (network, up to 10 s) and the RevenueCat / Superwall push.
    private func finishIdentify(_ outcome: IdentifyOutcome?) async {
        guard let outcome = outcome else { return }
        if let payload = outcome.identifyPayload {
            await eventQueue?.enqueue(payload)
        }
        // Fetch and merge web attribution if email is provided.
        //
        // this runs on EVERY identify — redundant or not — and must stay
        // OUTSIDE the suppression branch above. 2.1.10 returned early on a
        // redundant identify, which put this call out of reach and silently
        // created a permanent-loss bug: fetchAndMergeWebAttribution marks an
        // email hash "checked" ONLY after a definitive HTTP 200 (see
        // markWebAttributionChecked), specifically so a transient 5xx/timeout
        // retries on the next identify. With the early return, that next
        // identify was suppressed, so one transient failure lost web→app
        // attribution for the entire LIFETIME of the install.
        //
        // Running it unconditionally is cheap and correct: the lookup is
        // idempotent on its own terms, and after a successful 200 the marker
        // short-circuits it before any network I/O — one UserDefaults read per
        // identify, never a request. The waste that 2.1.10 set out to remove
        // (the request itself) stays removed.
        var mergedWebAttribution = false
        if let emailForLookup = outcome.emailForLookup {
            mergedWebAttribution = await fetchAndMergeWebAttribution(email: emailForLookup, generation: outcome.generation)
        }

        // Re-push to RevenueCat / Superwall only when what they hold changed: the
        // account-switch reset rotated datalyr_id (and cleared attribution), or a web match
        // added click ids. One push, after the merge, so an account switch is not pushed
        // twice. A plain identify changes neither.
        if outcome.didReset || mergedWebAttribution {
            scheduleAttributeSync(clearStale: outcome.didReset)
        }
    }

    /// One-time warning for config options that are stored but never read.
    ///
    /// Fires only when the caller set a NON-default value — an app that never
    /// touched these stays silent. Emitted via `misuseLog` (prints even with debug
    /// off) rather than `debugLog`, because the whole point is that the developer
    /// has a wrong belief about what the SDK is doing.
    private static var didWarnAboutIgnoredOptions = false
    private static func warnAboutIgnoredOptions(_ config: DatalyrConfig) {
        guard !didWarnAboutIgnoredOptions else { return }

        var ignored: [String] = []
        // Defaults: respectDoNotTrack = true, trackAppUpdates = true,
        // trackPerformance = false. Only a deviation is worth a warning.
        if config.respectDoNotTrack == false {
            ignored.append("respectDoNotTrack (no consent gate exists — collection is NOT limited)")
        }
        if config.ignoredIPEchoHost != nil {
            ignored.append("ipEchoHost (no longer needed)")
        }
        if let auto = config.autoEventConfig {
            if auto.trackAppUpdates == false {
                ignored.append("trackAppUpdates (app_update is manual-only via trackAppUpdate())")
            }
            if auto.trackPerformance == true {
                ignored.append("trackPerformance (the SDK emits no performance events)")
            }
        }

        guard !ignored.isEmpty else { return }
        didWarnAboutIgnoredOptions = true
        misuseLog("Ignored configuration option(s) — these are accepted but never read: " + ignored.joined(separator: "; "))
    }

    /// Fetch web attribution data for user and merge into mobile session
    /// Called automatically during identify() if email is provided
    /// - Returns: true when web attribution was merged into this install.
    @discardableResult
    private func fetchAndMergeWebAttribution(email: String, generation: Int) async -> Bool {
        // Web→app attribution is a one-time, install-time fact: a user either had a
        // web touch before installing or didn't, and that doesn't change. So resolve
        // it AT MOST ONCE per email per install. Without this, every identify(email)
        // — which apps call on each session/launch — would send a new
        // lookup, and nearly all of them find nothing. Skip if already done.
        let emailHash = Self.sha256Hex(email)
        if await webAttributionAlreadyChecked(emailHash) {
            debugLog("Web attribution already checked this install for this email; skipping lookup")
            return false
        }

        guard let apiKey = config?.apiKey else {
            debugLog("API key not available for web attribution fetch")
            return false
        }

        // log the hash prefix, not the raw email (PII), even in debug.
        debugLog("Fetching web attribution for email hash: \(emailHash.prefix(8))…")

        guard let url = URL(string: "https://api.datalyr.com/attribution/lookup") else {
            errorLog("Invalid attribution API URL")
            return false
        }

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(apiKey, forHTTPHeaderField: "X-Datalyr-API-Key")
            // bound the awaited lookup at 10s (matching the deferred path) instead of
            // inheriting URLSession.shared's 60s default — identify() awaits this inline, so a
            // degraded lookup could stall onboarding up to a minute.
            request.timeoutInterval = 10

            let body = ["email": email]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                errorLog("Invalid response from attribution API")
                return false
            }

            if httpResponse.statusCode != 200 {
                debugLog("Failed to fetch web attribution: \(httpResponse.statusCode)")
                return false  // transient/non-200 — do NOT mark checked, so it retries next identify
            }

            // parse the body BEFORE marking checked.
            //
            // This used to mark first. A body read/parse failure on an HTTP 200 — a
            // dropped connection mid-body, a truncated response, an HTML error page
            // served with a 200 — would then throw into the catch below with the
            // email already recorded as "checked", permanently suppressing this
            // once-per-install lookup for the lifetime of the install. That is the
            // same lifetime-loss class as the earlier fix (which moved this call out of the
            // identify-suppression branch), reintroduced two lines earlier and left
            // unfixed. RN closed it deliberately; iOS never got the port.
            //
            // Ordering now: non-200 returns without marking (above), a parse failure
            // throws without marking, and only a definitively parsed 200 marks —
            // so every failure mode retries on the next identify.
            let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any]

            // The answer belongs to the identity that asked. If reset() ran meanwhile
            // (logout / account switch), drop it: no checked-marker (reset cleared the set),
            // no merge into the new user's attribution, no bridge event on the new id.
            guard identityGeneration == generation else {
                debugLog("Web attribution answer arrived after a reset — dropped")
                return false
            }

            // Definitive 200 answer (found or not). Record it so repeated identify(email)
            // calls don't re-run this immutable, install-time lookup.
            await markWebAttributionChecked(emailHash)

            guard let json = parsed,
                  let found = json["found"] as? Bool,
                  found,
                  let attribution = json["attribution"] as? [String: Any] else {
                debugLog("No web attribution found for user")
                return false
            }

            debugLog("Web attribution found", data: [
                "visitor_id": attribution["visitor_id"] ?? "",
                "has_fbclid": attribution["fbclid"] != nil,
                "has_gclid": attribution["gclid"] != nil,
                "utm_source": attribution["utm_source"] ?? ""
            ])

            // Never record an identity-only result as a web match: a real
            // browser visitor with NO click found is an identity, not a touch.
            // The server answers found:false for these; this is a second check.
            // Same reasoning for a result whose visitor_id is
            // OUR OWN current visitor: that is this SDK's prior events
            // reflected back, not a web session.
            if (attribution["identity_only"] as? Bool) == true {
                debugLog("Web attribution is identity-only — skipping bridge event")
                return false
            }
            if let matchedVisitorId = attribution["visitor_id"] as? String,
               !matchedVisitorId.isEmpty, isOwnVisitorId(matchedVisitorId) {
                debugLog("Web attribution visitor is our own visitor id — skipping bridge event")
                return false
            }

            // Merge web attribution into current session
            var mergedData: [String: Any] = [
                "web_visitor_id": attribution["visitor_id"] ?? "",
                "web_user_id": attribution["user_id"] ?? "",
                "match_method": "email"
            ]

            // Add click IDs
            if let fbclid = attribution["fbclid"] { mergedData["fbclid"] = fbclid }
            if let gclid = attribution["gclid"] { mergedData["gclid"] = gclid }
            if let ttclid = attribution["ttclid"] { mergedData["ttclid"] = ttclid }
            if let gbraid = attribution["gbraid"] { mergedData["gbraid"] = gbraid }
            if let wbraid = attribution["wbraid"] { mergedData["wbraid"] = wbraid }
            for (key, value) in webMatchEventIds(attribution) { mergedData[key] = value }
            // Both `_fbp`/`_fbc` (the Meta cookie names, which the server reads) and the
            // bare keys.
            if let fbp = attribution["_fbp"] ?? attribution["fbp"] {
                mergedData["_fbp"] = fbp
                mergedData["fbp"] = fbp
            }
            if let fbc = attribution["_fbc"] ?? attribution["fbc"] {
                mergedData["_fbc"] = fbc
                mergedData["fbc"] = fbc
            }

            // Add UTM parameters
            if let utmSource = attribution["utm_source"] { mergedData["utm_source"] = utmSource }
            if let utmMedium = attribution["utm_medium"] { mergedData["utm_medium"] = utmMedium }
            if let utmCampaign = attribution["utm_campaign"] { mergedData["utm_campaign"] = utmCampaign }
            if let utmContent = attribution["utm_content"] { mergedData["utm_content"] = utmContent }
            if let utmTerm = attribution["utm_term"] { mergedData["utm_term"] = utmTerm }
            if let timestamp = attribution["timestamp"] { mergedData["web_timestamp"] = timestamp }

            // Canonical web→app bridge event — email and IP paths both fire
            // $web_attribution_matched, distinguished by match_method, so there is
            // one event name to look for.
            // (Previously this path fired $web_attribution_merged, which no reader
            // consumed — email-only matches never bridged webhook conversions.)
            //
            // Built before the merge (its payload is the pre-merge state, as before),
            // merged right after the last generation check, and enqueued LAST: a reset()
            // while enqueue is suspended must not receive the previous user's click ids.
            let bridgePayload = await prepareEvent("$web_attribution_matched", eventData: mergedData)
            guard identityGeneration == generation else {
                debugLog("Web attribution answer arrived after a reset — dropped")
                return false
            }
            await attributionManager?.mergeWebAttribution(attribution)
            if let bridgePayload = bridgePayload {
                await eventQueue?.enqueue(bridgePayload)
            }

            debugLog("Successfully merged web attribution into mobile session")
            return true

        } catch {
            errorLog("Error fetching web attribution: \(error.localizedDescription)")
            // Non-blocking - continue even if attribution fetch fails
            return false
        }
    }

    /// Whether a web-attribution `visitor_id` is this install's own id reflected back.
    /// The server keys SDK events on `anonymousId` (sent as `anonymousId` and
    /// `anonymous_id`) — `visitorId` is never
    /// sent, so comparing only against it (≤ 2.1.18) never caught a self-match.
    /// `visitorId` is still checked for safety.
    private func isOwnVisitorId(_ id: String) -> Bool {
        return (!anonymousId.isEmpty && id == anonymousId) || (!visitorId.isEmpty && id == visitorId)
    }

    // MARK: - Web attribution dedup (once per email per install)

    /// Deterministic string for a traits dictionary (sorted keys) so an
    /// unchanged identify produces an identical identity key across launches.
    private static func stableTraitsString(_ properties: UserProperties?) -> String {
        guard let properties = properties, !properties.isEmpty else { return "" }
        return properties.keys.sorted()
            .map { "\($0)=\(String(describing: properties[$0] ?? ""))" }
            .joined(separator: "&")
    }

    private static func sha256Hex(_ s: String) -> String {
        let digest = SHA256.hash(data: Data(s.lowercased().utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Storage key: emails (hashed, no raw PII) whose web→app attribution we've
    /// already definitively resolved/checked this install — so repeated
    /// identify(email) calls don't re-run the immutable, install-time lookup.
    private static let webAttributionCheckedKey = "datalyr_web_attribution_checked"

    private func webAttributionAlreadyChecked(_ emailHash: String) async -> Bool {
        guard let raw = await DatalyrStorage.shared.getString(Self.webAttributionCheckedKey) else { return false }
        return raw.split(separator: ",").contains(where: { $0 == emailHash })
    }

    private func markWebAttributionChecked(_ emailHash: String) async {
        let raw = await DatalyrStorage.shared.getString(Self.webAttributionCheckedKey) ?? ""
        var hashes = raw.split(separator: ",").map(String.init)
        guard !hashes.contains(emailHash) else { return }
        hashes.append(emailHash)
        if hashes.count > 20 { hashes = Array(hashes.suffix(20)) } // bound growth (rare account switches)
        await DatalyrStorage.shared.setString(Self.webAttributionCheckedKey, value: hashes.joined(separator: ","))
    }

    /// Fetch deferred web attribution on first app install via IP-based matching.
    /// Recovers attribution data (fbclid, utm_*, etc.) from a prelander web visit
    /// by matching the device's IP to a recent $app_download_click web event.
    /// Called automatically during initialize() while the lookup is still eligible
    /// (see AttributionManager.shouldAttemptDeferredLookup).
    ///
    /// Every exit path either marks the lookup resolved (the server answered) or leaves it
    /// open (nothing reached the server / nothing usable came back). An open lookup that
    /// failed is asked again while the app is open in the first hour (see
    /// askAgainIfLookupFailed), and at a later launch.
    ///
    /// A reset during the request does not lose an answer: see sender(ofLookupBy:).
    /// Call through DeferredLookupCoordinator.run, which keeps it single-flight.
    private func fetchDeferredWebAttribution(isTimeoutRetry timeoutRetried: Bool = false,
                                             isAskedAgain: Bool = false) async {
        guard let apiKey = config?.apiKey else {
            // Not an answer from the server — a later launch with a configured key retries.
            errorLog("API key not available for deferred attribution fetch — web→app match skipped")
            return
        }

        debugLog("Fetching deferred web attribution via IP matching...")

        guard let url = URL(string: "https://api.datalyr.com/attribution/deferred-lookup") else {
            errorLog("Invalid deferred attribution API URL")
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-Datalyr-API-Key")
        request.timeoutInterval = DeferredLookup.requestTimeout

        // Device context — the exact values the click-side fp_* capture approximates
        // from the redirect request's headers. This is what opens the server's tier-2
        // matcher (device-context-corroborated store clicks up to 7 days old); without
        // it the server only runs the short exact-IP window.
        //
        // att_status is read live right here, not taken from the init-time cache: the
        // user may have answered the ATT prompt since, and a workspace that matches iOS
        // installs only with tracking allowed decides on exactly this value.
        let attStatus = refreshATTStatus().status
        let deviceInfo = getDeviceInfo()

        // The ids that ask, and the mark that a request may reach the server, in one step for
        // reset(): it runs either before both (this request carries the new ids) or after both
        // (it sees the mark).
        // A reset since the lookup was allowed may have closed it: checked again here.
        await identityMutex.lock()
        guard attributionManager?.isDeferredLookupOpen() == true else {
            await identityMutex.unlock()
            debugLog("Deferred lookup not sent: a reset closed it")
            return
        }
        let asked = LookupAsk(identity: currentIdentity, device: LookupAsk.Device(
            osVersion: deviceInfo.osVersion, model: deviceInfo.model,
            timezone: deviceInfo.timezone, language: Locale.preferredLanguages.first
        ))
        let sentBefore = attributionManager?.markDeferredLookupSent() ?? false
        await identityMutex.unlock()

        let body = DeferredLookup.requestBody(
            osVersion: asked.device.osVersion,
            deviceModel: asked.device.model,
            timezone: asked.device.timezone,
            language: asked.device.language,
            attStatus: attStatus,
            anonymousId: asked.identity.anonymousId,
            installTime: attributionManager?.installTime()
        )
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        // Spend the attempt before the request goes out: a request that never returns
        // (app killed mid-flight, hung connection) must still count against the bound.
        // The one timeout retry belongs to the same attempt and spends nothing.
        if !timeoutRetried {
            attributionManager?.recordDeferredLookupAttempt()
        }

        if let sentAt = attributionManager?.now() { askAgain.lastRequestAt = sentAt }

        // every lookup that gets no usable answer is reported with how long it took.
        let startedAt = Date()
        let elapsedMs = { Int((Date().timeIntervalSince(startedAt) * 1000).rounded()) }

        let sending = LookupRequest()
        do {
            let (data, response) = try await sending.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                errorLog("Deferred attribution lookup got a non-HTTP response — it will be asked again")
                await lookupFailed(neverSent: false)
                await trackAttributionMatchOutcome(
                    askedBy: asked,
                    matched: false, reason: "request_failed", windowMinutes: nil,
                    extra: DeferredLookup.failureFieldsForNonHTTPResponse()
                        .merging(["elapsed_ms": elapsedMs()]) { a, _ in a }
                        .merging(timeoutRetried ? ["timeout_retry": true] : [:]) { a, _ in a }
                )
                return
            }

            if httpResponse.statusCode != 200 {
                // 5xx/408/429 are transient, so stay eligible. Anything else is definitive for
                // this install — a disabled route (410), a rejected key (401) or a malformed
                // request will not start working inside the match window.
                let retryable = DeferredLookup.disposition(forHTTPStatus: httpResponse.statusCode) == .retryLater
                if retryable {
                    await lookupFailed(neverSent: false)
                } else {
                    attributionManager?.markDeferredLookupResolved()
                    lookupAnswered()
                }
                errorLog("Deferred attribution lookup failed with status \(httpResponse.statusCode)"
                    + (retryable ? " — it will be asked again" : " — not retryable"))
                await trackAttributionMatchOutcome(
                    askedBy: asked,
                    matched: false, reason: "request_failed", windowMinutes: nil,
                    extra: DeferredLookup.failureFields(forHTTPStatus: httpResponse.statusCode)
                        .merging(["elapsed_ms": elapsedMs()]) { a, _ in a }
                        .merging(timeoutRetried ? ["timeout_retry": true] : [:]) { a, _ in a }
                )
                return
            }

            // Parse BEFORE marking resolved (same ordering as the email path): a truncated
            // body or an HTML error page served as 200 is not an answer, and must not burn
            // the install's one shot at the bridge.
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                errorLog("Deferred attribution lookup returned an unparseable body — it will be asked again")
                await lookupFailed(neverSent: false)
                await trackAttributionMatchOutcome(
                    askedBy: asked,
                    matched: false, reason: "request_failed", windowMinutes: nil,
                    extra: DeferredLookup.failureFieldsForUnreadableBody()
                        .merging(["elapsed_ms": elapsedMs()]) { a, _ in a }
                        .merging(timeoutRetried ? ["timeout_retry": true] : [:]) { a, _ in a }
                )
                return
            }

            lookupAnswered()

            // A parsed 200 is the server's definitive answer, matched or not — except
            // `att_not_authorized` (no answer until ATT is allowed) and a fresh
            // `no_candidates` (the click may not have arrived yet). See DeferredLookup.disposition.
            // Not `await`: installAgeMinutes() is a plain synchronous read of a
            // stored Date. Marking it await compiled and behaved identically but
            // warned, and `pod trunk push` fails validation on warnings.
            let installAge = attributionManager?.installAgeMinutes()
            let disposition = DeferredLookup.disposition(forBody: json, installAgeMinutes: installAge)
            if disposition == .awaitingATT {
                // The server did not look, so a reset leaves the lookup open.
                attributionManager?.undoDeferredLookupSent(before: sentBefore)
                if attStatus != 3 {
                    // The server did not look, so this request must not count against the
                    // install's attempts — the lookup after the user allows tracking needs
                    // them. Stays unresolved and is asked again on the next launch (the
                    // workspace may turn on matching without ATT). Remember the status it
                    // was declined at, so a change to authorized re-runs it at once.
                    attributionManager?.refundDeferredLookupAttempt()
                    await attributionManager?.recordDeferredLookupATTRefusal(status: attStatus)
                    debugLog("Deferred lookup waiting for ATT authorization (att_status \(attStatus))")
                } else {
                    // Declined although we sent 3 — not something a grant can fix, so the
                    // attempt stays spent (the attempt cap bounds it) and no grant re-run.
                    await attributionManager?.clearDeferredLookupATTRefusal()
                    errorLog("Deferred lookup declined as att_not_authorized with att_status 3")
                }
                if await attributionManager?.claimATTMissReport(status: attStatus) == true {
                    await reportMiss(askedBy: asked, answer: json,
                                     reason: DeferredLookup.attNotAuthorizedReason, extra: [:])
                }
                return
            }
            // Any other parsed answer replaces an earlier ATT refusal.
            await attributionManager?.clearDeferredLookupATTRefusal()
            // A match is resolved only once its event is saved (at the end). Everything else now.
            let match = (json["found"] as? Bool) == true ? json["attribution"] as? [String: Any] : nil
            if match == nil, disposition == .resolve {
                attributionManager?.markDeferredLookupResolved()
            }

            guard let attribution = match else {
                // A MISS is a measurement, not a non-event. This used to be a debug log
                // and nothing else, so the only installs that produced an event were the
                // ones that matched — which makes the match rate (matched / attempted)
                // uncomputable from event data, and a matcher whose threshold nobody can
                // observe is a matcher nobody can tune. The server's `reason` distinguishes
                // no_candidates / no_web_traffic / request_failed / not_enabled: four very
                // different problems that all looked identical from here.
                debugLog("No deferred web attribution found for this IP")
                let missReason = json["reason"] as? String ?? "no_candidates"
                let missExtra: EventData = timeoutRetried ? ["timeout_retry": true] : [:]
                await reportMiss(askedBy: asked, answer: json, reason: missReason, extra: missExtra)
                return
            }

            debugLog("Deferred web attribution found", data: [
                "visitor_id": attribution["visitor_id"] ?? "nil",
                "has_fbclid": attribution["fbclid"] != nil ? "YES" : "NO",
                "has_gclid": attribution["gclid"] != nil ? "YES" : "NO",
                "utm_source": attribution["utm_source"] ?? "nil"
            ])

            // Same guard as the email path: identity-only results and results
            // pointing at our own visitor id are not web touches — do not
            // merge and do not fire the bridge event.
            if (attribution["identity_only"] as? Bool) == true {
                attributionManager?.markDeferredLookupResolved()
                debugLog("Deferred web attribution is identity-only — skipping bridge event")
                await trackAttributionMatchOutcome(
                    askedBy: asked,
                    matched: false, reason: "identity_only",
                    windowMinutes: attribution["match_window_minutes"], extra: [:]
                )
                return
            }
            if let matchedVisitorId = attribution["visitor_id"] as? String,
               !matchedVisitorId.isEmpty,
               // The ids that asked too: a reset may have replaced them since.
               isOwnVisitorId(matchedVisitorId) || [asked.identity.anonymousId, asked.identity.visitorId].contains(matchedVisitorId) {
                attributionManager?.markDeferredLookupResolved()
                debugLog("Deferred web attribution visitor is our own visitor id — skipping bridge event")
                await trackAttributionMatchOutcome(
                    askedBy: asked,
                    matched: false, reason: "self_match",
                    windowMinutes: attribution["match_window_minutes"], extra: [:]
                )
                return
            }

            // Track match event for analytics
            var matchData: EventData = [
                "match_method": "ip"
            ]
            matchData["event_id"] = DeferredLookup.fixedEventId("$web_attribution_matched", anonymousId: asked.identity.anonymousId)
            if let webVisitorId = attribution["visitor_id"] { matchData["web_visitor_id"] = webVisitorId }
            if let webUserId = attribution["user_id"] { matchData["web_user_id"] = webUserId }
            if let fbclid = attribution["fbclid"] { matchData["fbclid"] = fbclid }
            if let gclid = attribution["gclid"] { matchData["gclid"] = gclid }
            if let ttclid = attribution["ttclid"] { matchData["ttclid"] = ttclid }
            if let gbraid = attribution["gbraid"] { matchData["gbraid"] = gbraid }
            if let wbraid = attribution["wbraid"] { matchData["wbraid"] = wbraid }
            for (key, value) in webMatchEventIds(attribution) { matchData[key] = value }
            // Emit both `_fbp`/`_fbc` (the names the server reads) and the
            // bare keys — see the email-path note above.
            if let fbp = attribution["_fbp"] ?? attribution["fbp"] {
                matchData["_fbp"] = fbp
                matchData["fbp"] = fbp
            }
            if let fbc = attribution["_fbc"] ?? attribution["fbc"] {
                matchData["_fbc"] = fbc
                matchData["fbc"] = fbc
            }
            if let utmSource = attribution["utm_source"] { matchData["utm_source"] = utmSource }
            if let utmMedium = attribution["utm_medium"] { matchData["utm_medium"] = utmMedium }
            if let utmCampaign = attribution["utm_campaign"] { matchData["utm_campaign"] = utmCampaign }
            if let utmContent = attribution["utm_content"] { matchData["utm_content"] = utmContent }
            if let utmTerm = attribution["utm_term"] { matchData["utm_term"] = utmTerm }
            // Ad ENTITY ids — the rename-proof join key back to synced spend. The UTMs
            // above carry the same entities by NAME, for display.
            if let v = attribution["campaign_id"] { matchData["campaign_id"] = v }
            if let v = attribution["adset_id"] { matchData["adset_id"] = v }
            if let v = attribution["ad_id"] { matchData["ad_id"] = v }
            if let v = attribution["placement"] { matchData["placement"] = v }
            if let v = attribution["site_source_name"] { matchData["site_source_name"] = v }
            if let timestamp = attribution["timestamp"] { matchData["web_timestamp"] = timestamp }

            // Paired with the miss branch above: together these two make
            // matched / (matched + missed) computable per workspace and per day.
            var matchStats: EventData = [:]
            matchStats["event_id"] = DeferredLookup.fixedEventId("$attribution_match", anonymousId: asked.identity.anonymousId)
            // Subscripting an absent key yields Optional.none, and boxing THAT as `Any`
            // produces a non-nil `Any` wrapping nil — it would sail past an is-NSNull
            // filter and send `<null>`. Bind each one instead.
            if let v = attribution["match_candidates"] { matchStats["match_candidates"] = v }
            if let v = attribution["match_score"] { matchStats["match_score"] = v }
            if let v = attribution["match_confidence"] { matchStats["match_confidence"] = v }
            if timeoutRetried { matchStats["timeout_retry"] = true }

            // Both events are decided and built, and the match merged, under the identity lock,
            // so no reset comes in between. Enqueued after it: a save to disk must not hold up
            // a logout reset().
            await identityMutex.lock()
            let sender = self.sender(ofLookupBy: asked)
            let bridgePayload = await prepareEvent("$web_attribution_matched", eventData: matchData, as: sender)
            if sender == nil {
                await attributionManager?.mergeWebAttribution(attribution)
            }
            let outcomePayload = await prepareEvent("$attribution_match", eventData: matchOutcomeData(
                matched: true,
                reason: "matched",
                windowMinutes: attribution["match_window_minutes"],
                extra: matchStats
            ), as: sender, replacing: asked.device.eventProperties)
            await identityMutex.unlock()

            // Resolved only once the event is on disk. If the save fails, or the app is closed
            // before it, the lookup stays open and a later launch asks again.
            let manager = attributionManager
            if let bridgePayload = bridgePayload, let queue = eventQueue {
                await queue.enqueue(bridgePayload, onceSaved: { manager?.markDeferredLookupResolved() })
            } else {
                manager?.markDeferredLookupResolved()
            }

            if let outcomePayload = outcomePayload { await eventQueue?.enqueue(outcomePayload) }

            debugLog("Deferred web attribution " + (sender == nil ? "merged" : "sent for the user who signed out"))
            // The match added click ids / UTMs: re-push them to RevenueCat / Superwall.
            if sender == nil { scheduleAttributeSync() }

        } catch {
            // Transport-level failure (offline, captive portal, timeout) — the common case
            // right after an App Store install. Nothing was answered, so the lookup stays
            // open and is asked again: in the first hour while the app is open, and at a later
            // launch inside the match window.
            errorLog("Error fetching deferred web attribution — it will be asked again", error: error)
            let neverSent = DeferredLookup.wasNeverSent(error, requestStarted: lookupRequestStarted(sending))
            if neverSent {
                // No network costs no attempt, and a reset leaves the lookup open.
                attributionManager?.undoDeferredLookupSent(before: sentBefore)
                if !timeoutRetried { attributionManager?.refundDeferredLookupAttempt() }
            }
            await lookupFailed(neverSent: neverSent)
            if neverSent {
                let isFirst: Bool = $askAgain.withLock { state in
                    defer { state.reportedOffline = true }
                    return !state.reportedOffline
                }
                guard isFirst else { return }
            }
            // Still reported: a workspace whose misses are overwhelmingly `request_failed`
            // has a connectivity/timeout problem, not an attribution problem, and those
            // two need completely different fixes. The lookup stays eligible regardless.
            // which kind of failure (timeout vs other network) and how long it took.
            var failure = DeferredLookup.failureFields(forTransportError: error)
            failure["elapsed_ms"] = elapsedMs()
            if timeoutRetried { failure["timeout_retry"] = true }
            // A slow answer used to be a failure that waited for the next launch. In the first
            // hour it is asked once more — but AFTER app_install, in the background, so the
            // retry never lengthens initialize() (see runLaunchLookupAndInstall).
            // One that was asked again waits for the next chance instead.
            if !timeoutRetried, !isAskedAgain, DeferredLookup.shouldRetryAfterTimeout(
                error, installAgeMinutes: attributionManager?.installAgeMinutes()
            ) {
                preInitLock.withLock { owesTimeoutRetry = true }
            }
            await trackAttributionMatchOutcome(
                askedBy: asked,
                matched: false, reason: "request_failed", windowMinutes: nil, extra: failure
            )
        }
    }

    /// Emit the outcome of one deferred web→app match attempt, matched or not.
    ///
    /// `$attribution_match` is deliberately separate from `$web_attribution_matched`:
    /// the latter is the BRIDGE event that downstream readers consume to thread web
    /// attribution onto mobile conversions, so it must keep firing only when there is a real
    /// match. This one is a report: it is sent for every definitive attempt, so the share
    /// of matched installs can be measured.
    private func trackAttributionMatchOutcome(
        askedBy asked: LookupAsk,
        matched: Bool,
        reason: String,
        windowMinutes: Any?,
        extra: EventData,
        note: String? = nil
    ) async {
        let data = matchOutcomeData(matched: matched, reason: reason, windowMinutes: windowMinutes, extra: extra)
        var replacing = asked.device.eventProperties
        let manager = attributionManager
        var onceSaved: (() -> Void)?
        await identityMutex.lock()
        // Only one note per install, and none once the ids that asked are gone.
        if let note = note, hasIdentity(asked), manager?.isIPv4NoteUsed() == false {
            replacing[IPv4Note.field] = note
            onceSaved = { manager?.markIPv4NoteUsed() }
        }
        let payload = await prepareEvent("$attribution_match", eventData: data,
                                         as: sender(ofLookupBy: asked), replacing: replacing)
        await identityMutex.unlock()
        if let payload = payload { await eventQueue?.enqueue(payload, onceSaved: onceSaved) }
    }

    /// The event about an answer that is a miss. If the answer asks for the IPv4 note, the event
    /// is sent from the background once the note is there or its time is over; nobody waits for it.
    private func reportMiss(askedBy asked: LookupAsk, answer json: [String: Any],
                            reason: String, extra: EventData) async {
        let windowMinutes = json["window_minutes"]
        guard let request = requestIPv4Note, let ask = IPv4Note.ask(fromLookupAnswer: json),
              hasIdentity(asked), IPv4Note.isAcceptedAnonymousId(asked.identity.anonymousId),
              attributionManager?.claimIPv4NoteRequest(ticket: ask.ticket) == true else {
            await trackAttributionMatchOutcome(
                askedBy: asked, matched: false, reason: reason, windowMinutes: windowMinutes, extra: extra
            )
            return
        }
        // The app stays awake until the event is saved. If iOS wants the time back first, the
        // event is saved without the note, and iOS waits for that, but never longer than a second.
        let stop = IPv4Note.Stop()
        let isSaved = DispatchSemaphore(value: 0)
        let time = noteBackgroundTime {
            stop.call()
            _ = isSaved.wait(timeout: .now() + 1)
        }
        let task = Task { [weak self] in
            defer {
                time?.end()
                isSaved.signal()
            }
            let note = await IPv4Note.fetch(ask, anonymousId: asked.identity.anonymousId, with: request, stop: stop)
            await self?.trackAttributionMatchOutcome(
                askedBy: asked, matched: false, reason: reason, windowMinutes: windowMinutes, extra: extra, note: note
            )
        }
        preInitLock.withLock { ipv4NoteTask = task }
    }

    /// False after a reset or an account switch since the lookup.
    private func hasIdentity(_ asked: LookupAsk) -> Bool {
        currentIdentity.anonymousId == asked.identity.anonymousId
    }

    private func matchOutcomeData(matched: Bool, reason: String, windowMinutes: Any?, extra: EventData) -> EventData {
        var data: EventData = [
            "provider": "mmp",
            "match_method": "ip",
            "matched": matched,
            "reason": reason
        ]
        if let windowMinutes = windowMinutes, !(windowMinutes is NSNull) {
            data["match_window_minutes"] = windowMinutes
        }
        for (k, v) in extra where !(v is NSNull) {
            data[k] = v
        }
        return data
    }

    /// Whose answer is it, if reset() ran since the request went out? For every answer, a match
    /// or not. Caller holds identityMutex.
    /// - A user was signed out: it stays theirs. Sent under the ids that asked, and nothing is
    ///   merged into the next user's data.
    /// - Nobody was signed in (nil): the same person with new ids, so the current ones.
    private func sender(ofLookupBy asked: LookupAsk) -> EventIdentity? {
        currentIdentity.signedInResets == asked.identity.signedInResets ? nil : asked.identity
    }

    /// The last request got no usable answer: wait for the network to come back, as long as
    /// the lookup may be asked again.
    private func lookupFailed(neverSent: Bool) async {
        askAgain.lastFailed = true
        guard let manager = attributionManager, await manager.mayAskDeferredLookupAgain(),
              let age = manager.installAgeMinutes() else {
            networkReturn.stop()
            return
        }
        networkReturn.start(offline: neverSent, seconds: (DeferredLookup.firstHourMinutes - age) * 60) { [weak self] in
            self?.askAgainOnNetworkReturn()
        }
    }

    private func lookupAnswered() {
        askAgain.lastFailed = false
        networkReturn.stop()
    }

    /// Create an alias for the current user
    ///
    /// While the current user id is provisional (pre-login) and `previousId` is nil, this is
    /// handled as `identify(newUserId)`: no reset and no `$alias` from the guest id.
    /// - Parameters:
    ///   - newUserId: New user identifier
    ///   - previousId: Previous user identifier (optional)
    public func alias(_ newUserId: String, previousId: String? = nil) async {
        // buffer pre-init alias (like track()/identify()) instead of dropping it.
        let shouldBuffer: Bool = preInitLock.withLock {
            if !initialized {
                if preInitIdentityQueue.count < DatalyrSDK.preInitQueueMax {
                    debugLog("Queuing pre-init alias: \(newUserId)")
                    preInitIdentityQueue.append(.alias(newUserId: newUserId, previousId: previousId))
                } else {
                    errorLog("Pre-init identity queue full, dropping alias: \(newUserId)")
                }
                return true
            }
            return false
        }
        if shouldBuffer { return }

        await identityMutex.lock()
        let current = currentUserSnapshot
        // While the current user id is provisional (pre-login), alias(newId) without an
        // explicit previousId is the sign-in: handle it exactly like identify(newId) — no
        // reset, no $alias. Defaulting previousId to the guest id would send the unguarded
        // $alias that the server merges unconditionally, which is what the
        // provisional path exists to avoid.
        if previousId == nil, current.id != nil, current.provisional {
            debugLog("alias(\(newUserId)) while provisional — handled as identify")
            let outcome = await identifyLocked(newUserId, properties: nil, provisional: false)
            await identityMutex.unlock()
            await finishIdentify(outcome)
            return
        }

        // Default previousId to the id the server knows anonymous events by: anonymousId.
        // visitorId is never sent, so an alias to it would match no earlier event.
        let previousUserId = previousId ?? current.id ?? anonymousId
        
        debugLog("Creating alias: \(newUserId) for \(previousUserId)")
        
        // Track $alias for identity resolution. The server matches the event
        // name `$alias` with camelCase `previousId`/`userId`; both casings and anonymous_id
        // are sent, as in the Node and React Native SDKs.
        // Built under the lock, enqueued after it (see prepareEvent).
        let aliasPayload = await prepareEvent("$alias", eventData: [
            "userId": newUserId,
            "previousId": previousUserId,
            "user_id": newUserId,
            "previous_id": previousUserId,
            "anonymous_id": anonymousId
        ])
        
        // Update current user. alias() asserts a real account id, so a provisional
        // (pre-login) state ends here.
        setCurrentUser(newUserId, provisional: false)
        await persistUserData()
        await identityMutex.unlock()
        if let aliasPayload = aliasPayload {
            await eventQueue?.enqueue(aliasPayload)
        }
    }
    
    /// Route a deep link to the attribution parser, buffering it if init hasn't finished.
    /// on a cold start from an ad click — the highest-value deep link of the install
    /// lifecycle — onOpenURL / SceneDelegate commonly fires while initialize() is still
    /// awaiting storage/network, when attributionManager is nil. The old optional-chain
    /// no-op silently dropped that URL. Buffer it and replay before checkAndTrackInstall().
    internal func routeDeepLink(_ url: URL) async {
        let buffered: Bool = preInitLock.withLock {
            if !initialized || attributionManager == nil {
                if preInitDeepLinkQueue.count < DatalyrSDK.preInitQueueMax {
                    debugLog("Buffering pre-init deep link: \(url.absoluteString)")
                    preInitDeepLinkQueue.append(url)
                } else {
                    errorLog("Pre-init deep-link queue full, dropping: \(url.absoluteString)")
                }
                return true
            }
            return false
        }
        if buffered { return }

        let params = await attributionManager?.handleDeepLink(url) ?? [:]
        await fireDeepLinkEvent(params)
    }

    /// emit a `$deep_link` event carrying the deep link's click-ids + lyr so a
    /// post-install re-engagement ad-click reaches DATALYR,
    /// not just the local attribution store + Superwall/RevenueCat client attributes. No-op
    /// when the URL carried nothing attributable.
    private func fireDeepLinkEvent(_ params: [String: String]) async {
        guard !params.isEmpty else { return }
        var eventData: EventData = [:]
        for (key, value) in params { eventData[key] = value }
        eventData["source"] = "deep_link"
        await track("$deep_link", eventData: eventData)
    }

    /// Reset the current user session
    ///
    /// With RevenueCat / Superwall: on logout call `Purchases.shared.logOut()` /
    /// `Superwall.shared.reset()` FIRST, then this. The sync handlers receive the new
    /// `datalyr_id` just after this returns.
    public func reset() async {
        guard initializedLocked else {
            errorLog("SDK not initialized. Call initialize() first.")
            return
        }
        await identityMutex.lock()
        await resetLocked()
        await identityMutex.unlock()
        // New datalyr_id, previous user's attribution gone: push, clearing stale keys.
        scheduleAttributeSync(clearStale: true)
    }

    /// reset() body. Caller holds identityMutex.
    private func resetLocked() async {
        debugLog("Resetting user session")

        // Clear user data and rotate the ids BEFORE the first await, so nothing built
        // while this suspends (a track() on another task) pairs the old ids with no user.
        // All under one lock, so currentIdentity never mixes the old ids with the new ones.
        let newVisitorId = generateUUID()
        let newAnonymousId = "anon_\(generateUUID())"
        let signedOut: Bool = identityStateLock.withLock {
            let wasSignedIn = _currentUserId != nil && !_currentUserIsProvisional
            if wasSignedIn { _signedInResets += 1 }
            _currentUserId = nil
            _currentUserIsProvisional = false
            _identityGeneration += 1
            userProperties.removeAll()
            visitorId = newVisitorId
            anonymousId = newAnonymousId
            return wasSignedIn
        }
        attributionManager?.closeDeferredLookupAtReset()
        if signedOut { await DatalyrStorage.shared.setBool(StorageKeys.searchAdsEventDropped, value: true) }

        // Generate a new session ID
        sessionId = await refreshSessionId()
        autoEventsManager?.updateSessionId(sessionId)  // keep auto-events session in lockstep

        // The anonymousId is regenerated too (above): it, not visitorId, is the id the server
        // knows this install by. Left as it is, the next user to sign in would be joined with
        // the one who signed out.

        // Clear stored user data
        await DatalyrStorage.shared.removeValue(StorageKeys.userId)
        await DatalyrStorage.shared.removeValue(StorageKeys.userIdProvisional)
        await DatalyrStorage.shared.removeValue(StorageKeys.userProperties)
        // Clear the identify dedup key so the NEXT identify after a
        // logout/account switch always re-emits (new identity must relink).
        await DatalyrStorage.shared.removeValue(StorageKeys.lastIdentityKey)
        await DatalyrStorage.shared.setString(StorageKeys.visitorId, value: visitorId)
        await DatalyrStorage.shared.setString(StorageKeys.anonymousId, value: anonymousId)

        // drop the web-attribution-checked marker set. It dedupes the once-per-email
        // lookup against attribution we're about to wipe; leaving it would permanently block
        // re-recovery if the same user re-identifies on this install (logout/login, QA flows).
        await DatalyrStorage.shared.removeValue(Self.webAttributionCheckedKey)

        // Clear attribution data
        await attributionManager?.clearAttributionData()

        // also clear the multi-touch journey. reset() wipes the current attribution but
        // left the persisted journey (touchpoints/first-last touch) intact, so a logout→login-as-B
        // carried user A's journey into B's identity. Mirrors clearAttributionData above.
        await JourneyManager.shared.clearJourney()

        // a new user identity should start a fresh SKAN conversion-value window,
        // so reset the persisted high-water (NOT the per-install registration flag).
        UnifiedAttributionTracker.shared.resetConversionState()

        debugLog("User session reset complete")
    }
    
    /// Sends the saved events now. Returns when they are sent, or when sending has to wait
    /// (the device is offline, or the server asked for a pause).
    public func flush() async {
        guard initialized else {
            errorLog("SDK not initialized. Call initialize() first.")
            return
        }
        
        debugLog("Flushing event queue")
        await eventQueue?.flush()
    }
    
    /// Get current SDK status
    /// - Returns: SDK status information
    public func getStatus() -> SDKStatus {
        let queueStats = eventQueue?.getStats() ?? QueueStats(queueSize: 0, isProcessing: false, isOnline: true)
        let attribution = attributionManager?.getAttributionData() ?? AttributionData()
        
        return SDKStatus(
            initialized: initialized,
            workspaceId: config?.workspaceId ?? "",
            visitorId: visitorId,
            anonymousId: anonymousId,
            sessionId: sessionId,
            currentUserId: currentUserId,
            queueStats: queueStats,
            attribution: attribution
        )
    }
    
    /// Get current attribution data (includes journey tracking data)
    /// - Returns: Attribution data merged with journey tracking data
    public func getAttributionData() -> AttributionData {
        return attributionManager?.getAttributionData() ?? AttributionData()
    }

    /// Get journey tracking data (first-touch, last-touch, touchpoint count)
    /// - Returns: Dictionary with journey tracking data
    public func getJourneyData() -> [String: Any] {
        return JourneyManager.shared.getAttributionData()
    }

    /// Get journey tracking summary for debugging
    /// - Returns: Journey summary with key metrics
    public func getJourneySummary() -> JourneySummary {
        return JourneyManager.shared.getJourneySummary()
    }

    /// Get full customer journey (all touchpoints)
    /// - Returns: Array of touchpoints
    public func getJourney() -> [TouchPoint] {
        return JourneyManager.shared.getJourney()
    }

    /// Get the persistent anonymous ID
    /// - Returns: Anonymous identifier
    public func getAnonymousId() -> String {
        return anonymousId
    }

    /// A UUID the app can pass as `appAccountToken` to a StoreKit 2 purchase
    /// (`product.purchase(options: [.appAccountToken(token)])`), so a later App Store
    /// server notification for that purchase can be tied back to this install.
    ///
    /// It is the UUID inside this install's anonymous id (`anon_<UUID>`), so it maps back
    /// to the id every event already carries without any lookup table. It changes when
    /// `reset()` rotates the anonymous id. nil before `initialize()`, or when the stored
    /// anonymous id is not in the `anon_<UUID>` form.
    ///
    /// The SDK does not call StoreKit and does not change any purchase: using this is up to
    /// the app.
    public func appAccountToken() -> UUID? {
        return DatalyrSDK.appAccountToken(fromAnonymousId: anonymousId)
    }

    /// The UUID in an `anon_<UUID>` anonymous id, else nil.
    internal static func appAccountToken(fromAnonymousId id: String) -> UUID? {
        let prefix = "anon_"
        guard id.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(id.dropFirst(prefix.count)))
    }

    /// Set attribution data manually
    /// - Parameter data: Attribution data to set
    public func setAttributionData(_ data: AttributionData) async {
        await attributionManager?.setAttributionData(data)
    }

    /// Get deferred deep link attribution data
    /// - Returns: Always nil. Deferred web-to-app attribution is matched on the server
    ///   and applied to events automatically; read it with `getAttributionData()`.
    @available(*, deprecated, message: "Always returns nil. Web-to-app attribution is applied automatically; use getAttributionData().")
    public func getDeferredAttributionData() -> DeferredDeepLinkResult? {
        return nil
    }

    /// Get Apple Search Ads attribution data
    /// - Returns: Apple Search Ads attribution if available
    public func getAppleSearchAdsAttribution() -> AppleSearchAdsAttribution? {
        return platformIntegrationManager?.getAppleSearchAdsAttribution()
    }

    /// Get platform integration status
    /// - Returns: Dictionary with platform availability status
    public func getPlatformIntegrationStatus() -> [String: Bool] {
        return [
            "appleSearchAds": platformIntegrationManager?.isAppleSearchAdsAvailable() ?? false
        ]
    }

    // MARK: - App Tracking Transparency (ATT)

    /// Update tracking authorization status on all platform SDKs
    /// Call this AFTER the user responds to the ATT permission dialog
    ///
    /// Example usage:
    /// ```swift
    /// ATTrackingManager.requestTrackingAuthorization { status in
    ///     Task {
    ///         await DatalyrSDK.shared.updateTrackingAuthorization(status: status)
    ///     }
    /// }
    /// ```
    public func updateTrackingAuthorization(status: UInt? = nil) async {
        guard initialized else {
            errorLog("SDK not initialized. Call initialize() first.")
            return
        }

        // Refresh cached advertiser data after ATT status change
        let refreshed = refreshATTStatus(reported: status)

        // Track ATT status event
        let attStatus = status ?? refreshed.status
        let statusName: String
        switch attStatus {
        case 0: statusName = "notDetermined"
        case 1: statusName = "restricted"
        case 2: statusName = "denied"
        case 3: statusName = "authorized"
        default: statusName = "unknown"
        }

        await track("$att_status", eventData: [
            "status": attStatus,
            "status_name": statusName,
            "authorized": attStatus == 3
        ])

        debugLog("ATT status updated: \(statusName) (\(attStatus))")

        // idfa / att_status attributes changed: re-push them to RevenueCat / Superwall.
        scheduleAttributeSync()

        // Tracking was just allowed: if the server declined the lookup for lack of ATT, it
        // can answer now. Not awaited, so the caller (and requestTrackingAuthorization's
        // continuation) is not held up by the network.
        if refreshed.becameAuthorized {
            Task { await self.rerunDeferredLookupAfterATTGrant() }
        }
    }

    /// Re-read the ATT status live and refresh the cached advertiser data (IDFA, att_status)
    /// that every event carries. `reported` is a status handed to us by the ATT callback,
    /// preferred over the live read when given. Returns whether this read is the transition
    /// to authorized (see DeferredLookupCoordinator.observeATTStatus).
    @discardableResult
    private func refreshATTStatus(reported: UInt? = nil) -> (status: UInt, becameAuthorized: Bool) {
        guard let manager = platformIntegrationManager else {
            return (reported ?? PlatformIntegrationManager.liveTrackingAuthorizationStatus(), false)
        }
        cachedAdvertiserData = manager.getAdvertiserData()
        let status = reported ?? manager.getTrackingAuthorizationStatus()
        return (status, deferredLookupCoordinator.observeATTStatus(status))
    }

    /// `initialized`, read under the lock initialize() sets it under.
    private var initializedLocked: Bool {
        preInitLock.withLock { initialized }
    }

    /// Run the deferred web→app lookup if the install is still eligible (inside the 7-day
    /// window, not resolved, attempts left).
    /// Single-flight: a call while a lookup is in flight queues a re-run instead of
    /// starting a second request.
    /// The launch sequence: the deferred lookup (awaited, as before: a match is merged into
    /// `app_install`), then `app_install`, then — not awaited — the one retry of a lookup
    /// that timed out in the first hour after install. initialize() therefore waits at worst
    /// one lookup timeout, exactly as in 2.2.0; a match found by the retry is merged and
    /// sent as `$web_attribution_matched` afterwards, like a match on a later launch.
    /// Returns the retry task (tests await it), or nil when no retry is owed.
    @discardableResult
    internal func runLaunchLookupAndInstall() async -> Task<Void, Never>? {
        // Gated on the lookup not having SUCCEEDED yet rather than on first launch: the
        // first-launch marker is written during attribution init, before this call, so it is
        // spent whether or not the lookup ever reached the server.
        // shouldAttemptDeferredLookup() bounds the retries.
        await runDeferredLookupIfEligible()
        // Check for app install (after SDK is marked as initialized)
        await checkAndTrackInstall()
        await sendOwedSearchAdsFollowUp()
        return startOwedTimeoutRetry()
    }

    /// Starts the background retry owed by a first-hour timeout, if any.
    internal func startOwedTimeoutRetry() -> Task<Void, Never>? {
        let owed: Bool = preInitLock.withLock {
            let o = owesTimeoutRetry
            owesTimeoutRetry = false
            return o
        }
        guard owed, let manager = attributionManager else { return nil }
        return Task { [weak self] in
            guard let self = self else { return }
            await self.deferredLookupCoordinator.run(
                isEligible: { manager.isDeferredLookupOpen() },
                lookup: { [weak self] in await self?.fetchDeferredWebAttribution(isTimeoutRetry: true) }
            )
        }
    }

    internal func runDeferredLookupIfEligible() async {
        guard initializedLocked, config?.enableAttribution == true, let manager = attributionManager else { return }
        await deferredLookupCoordinator.run(
            isEligible: { await manager.shouldAttemptDeferredLookup() },
            lookup: { [weak self] in await self?.fetchDeferredWebAttribution() }
        )
    }

    /// Re-run after tracking became authorized — ONLY when the server's last answer was
    /// `att_not_authorized`. Workspaces that match without ATT never send that answer, so for
    /// them a grant changes nothing (a `no_candidates` kept open for a click that arrives late, or
    /// a failed request, waits for the next launch exactly as in 2.1.17).
    internal func rerunDeferredLookupAfterATTGrant() async {
        guard initializedLocked, config?.enableAttribution == true, let manager = attributionManager else { return }
        await deferredLookupCoordinator.run(
            isEligible: {
                guard await manager.deferredLookupRefusedATTStatus() != nil else { return false }
                return await manager.shouldAttemptDeferredLookup()
            },
            lookup: { [weak self] in await self?.fetchDeferredWebAttribution() }
        )
        // Already off the launch path: a timeout here is retried straight away.
        await startOwedTimeoutRetry()?.value
    }

    /// Asks a lookup that failed once more, while the user is still in the app. Only after a
    /// request that got no usable answer, in the first hour after install, at least
    /// `askAgainGap` seconds after the last request, and never while one is under way.
    internal func askAgainIfLookupFailed() async {
        // Before run(): even a check that says no takes the single place for a moment, and the
        // launch lookup would then not be waited for.
        guard askAgain.lastFailed, initializedLocked, config?.enableAttribution == true,
              let manager = attributionManager else { return }
        await deferredLookupCoordinator.run(
            onlyIfIdle: true,
            isEligible: { [weak self] in
                guard let self = self, self.askAgain.lastFailed else { return false }
                guard await manager.mayAskDeferredLookupAgain() else {
                    self.networkReturn.stop()
                    return false
                }
                return self.askAgainWait <= 0 && !self.networkReturn.isKnownOffline
            },
            lookup: { [weak self] in await self?.fetchDeferredWebAttribution(isAskedAgain: true) }
        )
    }

    /// Seconds until the lookup may be asked again.
    private var askAgainWait: TimeInterval {
        guard let last = askAgain.lastRequestAt, let now = attributionManager?.now() else { return 0 }
        let passed = now.timeIntervalSince(last)
        // Negative: the clock was moved back, so the wait can no longer be measured.
        return passed < 0 ? 0 : max(askAgainGap - passed, 0)
    }

    /// The network came back: ask, once the time between two requests is over.
    private func askAgainOnNetworkReturn() {
        Task { [weak self] in
            if let wait = self?.askAgainWait, wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64((wait + 0.05) * 1_000_000_000))
            }
            await self?.askAgainIfLookupFailed()
        }
    }

    /// Foreground hook: re-read ATT (apps often call ATTrackingManager themselves) so events
    /// carry the current status, and start the post-grant re-run when tracking was just
    /// allowed. Returns the started task (tests await it).
    @discardableResult
    internal func refreshATTOnForeground() -> Task<Void, Never>? {
        guard initializedLocked else { return nil }
        guard refreshATTStatus().becameAuthorized else { return nil }
        return Task { await self.rerunDeferredLookupAfterATTGrant() }
    }

    #if DEBUG
    /// Test support: wire an isolated instance without running initialize() (no event
    /// queue unless given, no network besides the lookup itself).
    internal func configureForDeferredLookupTesting(
        config: DatalyrConfig,
        attributionManager: AttributionManager,
        platformIntegrationManager: PlatformIntegrationManager,
        eventQueue: DatalyrEventQueue? = nil
    ) {
        networkReturn.watchesRealNetwork = false
        requestIPv4Note = nil
        noteBackgroundTime = { _ in nil }
        self.eventQueue = eventQueue
        self.config = config
        self.attributionManager = attributionManager
        self.platformIntegrationManager = platformIntegrationManager
        refreshATTStatus()
        preInitLock.withLock { initialized = true }
    }

    /// Test support: load the persisted ids + user state exactly as initialize() does
    /// (a "relaunch" over the same storage).
    internal func loadIdentityForTesting() async {
        visitorId = await getOrCreateVisitorId()
        anonymousId = await getOrCreateAnonymousId()
        sessionId = await getOrCreateSessionId()
        setCurrentUser(nil, provisional: false)
        userProperties = [:]
        await loadPersistedUserData()
    }

    /// Test support: whether the current user id is provisional.
    internal var currentUserIsProvisionalForTesting: Bool { currentUserIsProvisional }
    #endif

    /// Check if App Tracking Transparency is authorized
    /// - Returns: true if ATT is authorized or not required (pre-iOS 14.5)
    public func isTrackingAuthorized() -> Bool {
        return platformIntegrationManager?.isTrackingAuthorized() ?? true
    }

    /// Get current ATT authorization status
    /// - Returns: 0 = notDetermined, 1 = restricted, 2 = denied, 3 = authorized
    public func getTrackingAuthorizationStatus() -> UInt {
        return platformIntegrationManager?.getTrackingAuthorizationStatus() ?? 3
    }

    /// Request ATT permission and update platform SDKs
    /// Convenience method that handles the full ATT flow
    ///
    /// - Returns: The ATT authorization status after user response
    #if os(iOS)
    @available(iOS 14.5, *)
    public func requestTrackingAuthorization() async -> UInt {
        #if canImport(AppTrackingTransparency)
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                ATTrackingManager.requestTrackingAuthorization { status in
                    Task {
                        await self.updateTrackingAuthorization(status: status.rawValue)
                        continuation.resume(returning: status.rawValue)
                    }
                }
            }
        }
        #else
        return 3 // authorized
        #endif
    }

    /// Static convenience method for requesting ATT
    @available(iOS 14.5, *)
    public static func requestTrackingAuthorization() async -> UInt {
        return await shared.requestTrackingAuthorization()
    }
    #endif

    // MARK: - IDFA Access

    /// Get the IDFA (Identifier for Advertisers) if ATT is authorized
    /// - Returns: IDFA string or nil if not authorized/available
    public func getIDFA() -> String? {
        return platformIntegrationManager?.getIDFA()
    }

    /// Static convenience method to get IDFA
    public static func getIDFA() -> String? {
        return shared.getIDFA()
    }

    /// Get advertiser data dictionary for server-side API calls
    /// Contains: idfa (if authorized), att_status, tracking_authorized
    public func getAdvertiserData() -> [String: Any] {
        return platformIntegrationManager?.getAdvertiserData() ?? [
            "att_status": getTrackingAuthorizationStatus(),
            "tracking_authorized": isTrackingAuthorized()
        ]
    }

    /// Static convenience method for advertiser data
    public static func getAdvertiserData() -> [String: Any] {
        return shared.getAdvertiserData()
    }

    // MARK: - Third-Party Integration Methods

    /// Bind a provider-side user id to this install.
    ///
    /// Call with EXACTLY the id you hand the provider — e.g.
    /// `await DatalyrSDK.shared.bindProviderIdentity(namespace: "revenuecat", providerUserId: Purchases.shared.appUserID)`
    /// right after configuring that SDK. Emits a deterministic identity edge
    /// (install ↔ ext:<namespace>) so the provider's webhooks are matched to this
    /// person without forwarding `datalyr_id` as an attribute. Safe to call on
    /// every launch: the same link is stored once.
    public func bindProviderIdentity(namespace: String, providerUserId: String) async {
        let ns = namespace.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let id = providerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ns.isEmpty, !id.isEmpty else {
            errorLog("bindProviderIdentity requires a namespace and a provider user id")
            return
        }
        await track("$provider_identity_bound", eventData: [
            "external_ids": [ns: id],
            "provider_namespace": ns,
        ])
        scheduleAttributeSync()
    }

    // MARK: - RevenueCat / Superwall attribute sync

    /// Keep RevenueCat's subscriber attributes in step with DATALYR. `handler` receives
    /// `getRevenueCatAttributes()` on the main thread, asynchronously: once after this call
    /// (or when `initialize()` finishes, if it has not yet), and again just after each of:
    /// `reset()` (including the reset inside `identify()` on an account switch), a web→app
    /// attribution match, `bindProviderIdentity()`, `updateTrackingAuthorization(status:)`.
    /// The attributes are built on the main thread at delivery time, so the handler always
    /// gets the current values. Pass `nil` to stop. One handler: a new call replaces the
    /// previous one.
    ///
    /// After a reset the dictionary also carries every attribution key the previous user
    /// had and the new one does not, set to `""`, which RevenueCat treats as a delete.
    ///
    /// ```swift
    /// DatalyrSDK.shared.syncRevenueCatAttributes { attrs in
    ///     Purchases.shared.attribution.setAttributes(attrs)
    /// }
    /// ```
    ///
    /// **Order:** register and `identify()` BEFORE showing the paywall.
    /// On login call `Purchases.shared.logIn(userId)` FIRST, then `identify(userId)`.
    /// On logout call `Purchases.shared.logOut()` FIRST, then `DatalyrSDK.shared.reset()`.
    /// In the other order the new `datalyr_id` lands on the RevenueCat user that is about
    /// to be logged out.
    public func syncRevenueCatAttributes(_ handler: (([String: String]) -> Void)?) {
        attributeSyncLock.withLock { revenueCatSyncHandler = handler }
        if handler != nil { scheduleAttributeSync(superwall: false) }
    }

    /// Keep Superwall's user attributes in step with DATALYR. `handler` receives
    /// `getSuperwallAttributes()` on the main thread, asynchronously: once after this call
    /// (or when `initialize()` finishes, if it has not yet), and again just after each of:
    /// `reset()` (including the reset inside `identify()` on an account switch), a web→app
    /// attribution match, `bindProviderIdentity()`, `updateTrackingAuthorization(status:)`.
    /// The attributes are built on the main thread at delivery time, so the handler always
    /// gets the current values. Pass `nil` to stop. One handler: a new call replaces the
    /// previous one.
    ///
    /// ```swift
    /// DatalyrSDK.shared.syncSuperwallAttributes { attrs in
    ///     Superwall.shared.setUserAttributes(attrs)
    /// }
    /// ```
    ///
    /// **Order:** register and `identify()` BEFORE showing the paywall.
    /// On login call `Superwall.shared.identify(userId:)` FIRST, then `identify(userId)`.
    /// On logout call `Superwall.shared.reset()` FIRST, then `DatalyrSDK.shared.reset()`.
    /// In the other order Superwall's reset wipes the attributes DATALYR just pushed,
    /// including the new `datalyr_id`. (A previous user's attribution keys are not cleared
    /// by DATALYR for Superwall; `Superwall.shared.reset()` clears them.)
    public func syncSuperwallAttributes(_ handler: (([String: String]) -> Void)?) {
        attributeSyncLock.withLock { superwallSyncHandler = handler }
        if handler != nil { scheduleAttributeSync(revenueCat: false) }
    }

    /// Static convenience for `syncRevenueCatAttributes(_:)`.
    public static func syncRevenueCatAttributes(_ handler: (([String: String]) -> Void)?) {
        shared.syncRevenueCatAttributes(handler)
    }

    /// Static convenience for `syncSuperwallAttributes(_:)`.
    public static func syncSuperwallAttributes(_ handler: (([String: String]) -> Void)?) {
        shared.syncSuperwallAttributes(handler)
    }

    /// RevenueCat keys that describe the user's acquisition (not the device). After a reset
    /// a key the new attributes lack is sent as "" so RevenueCat deletes the previous
    /// user's value (setAttributes merges). `datalyr_id`, `$idfa` and `$attConsentStatus`
    /// are always current, so they are not listed.
    internal static let revenueCatClearableKeys: [String] = [
        "$mediaSource", "$campaign", "$adGroup", "$ad", "$keyword",
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content",
        "lyr", "fbclid", "gclid", "ttclid", "wbraid", "gbraid", "network", "creative_id",
        "campaign_id", "adset_id", "ad_id", "placement", "site_source_name",
    ]

    /// Deliver the current attributes to the registered handlers, fire-and-forget on the
    /// main queue. Never awaited, so an app that blocks the main thread waiting on
    /// reset()/identify() cannot deadlock. The attributes are built on the main thread when
    /// the delivery runs (not when it is scheduled), and the main queue is FIFO, so a
    /// delivery can never hand a provider an older datalyr_id than one before it.
    /// No-op before init: initialize() schedules one when it finishes.
    internal func scheduleAttributeSync(revenueCat: Bool = true, superwall: Bool = true, clearStale: Bool = false) {
        guard initializedLocked else { return }
        DispatchQueue.main.async { [weak self] in
            self?.deliverAttributeSync(revenueCat: revenueCat, superwall: superwall, clearStale: clearStale)
        }
    }

    private func deliverAttributeSync(revenueCat: Bool, superwall: Bool, clearStale: Bool) {
        let (rc, sw) = attributeSyncLock.withLock { (revenueCatSyncHandler, superwallSyncHandler) }
        if revenueCat, let rc = rc {
            var attrs = getRevenueCatAttributes()
            if clearStale {
                for key in Self.revenueCatClearableKeys where attrs[key] == nil { attrs[key] = "" }
            }
            rc(attrs)
        }
        if superwall, let sw = sw {
            sw(getSuperwallAttributes())
        }
    }

    /// Get attribution data formatted for Superwall's `setUserAttributes()`
    /// Returns a flat `[String: String]` dictionary with only non-empty values
    ///
    /// Usage:
    /// ```swift
    /// Superwall.shared.setUserAttributes(DatalyrSDK.shared.getSuperwallAttributes())
    /// ```
    public func getSuperwallAttributes() -> [String: String] {
        let attribution = attributionManager?.getAttributionData() ?? AttributionData()
        let advertiser = cachedAdvertiserData
        var attrs: [String: String] = [:]

        func set(_ key: String, _ value: Any?) {
            guard let v = value else { return }
            if v is NSNull { return }
            let str: String
            if let s = v as? String {
                str = s
            } else {
                str = "\(v)"
            }
            guard !str.isEmpty, str != "nil", str != "<null>" else { return }
            attrs[key] = str
        }

        set("datalyr_id", anonymousId.isEmpty ? nil : anonymousId) // the wire/visitor_id id, NOT visitorId (never sent)
        set("media_source", attribution.utmSource)
        set("campaign", attribution.utmCampaign)
        set("adgroup", attribution.adsetId ?? attribution.utmContent)
        set("ad", attribution.adId)
        set("keyword", attribution.keyword)
        set("network", attribution.network)
        set("utm_source", attribution.utmSource)
        set("utm_medium", attribution.utmMedium)
        set("utm_campaign", attribution.utmCampaign)
        set("utm_term", attribution.utmTerm)
        set("utm_content", attribution.utmContent)
        set("lyr", attribution.lyr)
        // Raw ad ENTITY ids. `campaign`/`adgroup`/`ad` above are the provider's
        // conventional keys and carry NAMES when no id is known; these are the
        // ids themselves, so a Superwall audience filter can target by ad
        // without breaking the moment a buyer renames the campaign.
        set("campaign_id", attribution.campaignId)
        set("adset_id", attribution.adsetId)
        set("ad_id", attribution.adId)
        set("placement", attribution.placement)
        set("site_source_name", attribution.siteSourceName)
        set("fbclid", attribution.fbclid)
        set("gclid", attribution.gclid)
        set("ttclid", attribution.ttclid)
        set("idfa", advertiser?["idfa"])
        if let attRaw = advertiser?["att_status"] {
            let attInt = (attRaw as? Int) ?? Int("\(attRaw)")
            if let attInt = attInt {
                let statusMap: [Int: String] = [0: "notDetermined", 1: "restricted", 2: "denied", 3: "authorized"]
                set("att_status", statusMap[attInt] ?? "\(attRaw)")
            }
        }

        return attrs
    }

    /// Get attribution data formatted for RevenueCat's `Purchases.shared.attribution.setAttributes()`
    /// Returns a flat `[String: String]` dictionary with `$`-prefixed reserved keys
    ///
    /// Usage:
    /// ```swift
    /// Purchases.shared.attribution.setAttributes(DatalyrSDK.shared.getRevenueCatAttributes())
    /// ```
    public func getRevenueCatAttributes() -> [String: String] {
        let attribution = attributionManager?.getAttributionData() ?? AttributionData()
        let advertiser = cachedAdvertiserData
        var attrs: [String: String] = [:]

        func set(_ key: String, _ value: Any?) {
            guard let v = value else { return }
            if v is NSNull { return }
            let str: String
            if let s = v as? String {
                str = s
            } else {
                str = "\(v)"
            }
            guard !str.isEmpty, str != "nil", str != "<null>" else { return }
            attrs[key] = str
        }

        // Datalyr visitor id — CUSTOM key, deliberately un-prefixed: RevenueCat
        // reserves the `$` namespace for its own attribute vocabulary and strips
        // unknown `$` keys, so the old `$datalyrId` never reached the webhook
        // and killed the deterministic visitor-id match. The server reads
        // `datalyr_id`.
        set("datalyr_id", anonymousId.isEmpty ? nil : anonymousId) // the wire/visitor_id id, NOT visitorId (never sent)

        // Reserved attributes ($ prefix)
        set("$mediaSource", attribution.utmSource)
        set("$campaign", attribution.utmCampaign)
        set("$adGroup", attribution.adsetId)
        set("$ad", attribution.adId)
        set("$keyword", attribution.keyword)
        set("$idfa", advertiser?["idfa"])
        if let attStatus = advertiser?["att_status"] as? UInt {
            let statusMap: [UInt: String] = [0: "notDetermined", 1: "restricted", 2: "denied", 3: "authorized"]
            set("$attConsentStatus", statusMap[attStatus] ?? "\(attStatus)")
        }

        // Custom attributes
        set("utm_source", attribution.utmSource)
        set("utm_medium", attribution.utmMedium)
        set("utm_campaign", attribution.utmCampaign)
        set("utm_term", attribution.utmTerm)
        set("utm_content", attribution.utmContent)
        set("lyr", attribution.lyr)
        set("fbclid", attribution.fbclid)
        set("gclid", attribution.gclid)
        set("ttclid", attribution.ttclid)
        set("wbraid", attribution.wbraid)
        set("gbraid", attribution.gbraid)
        set("network", attribution.network)
        set("creative_id", attribution.creativeId)
        // Raw ad ENTITY ids alongside RevenueCat's reserved $adGroup/$ad above,
        // which carry only the ad-set/ad level. campaign_id in particular has no
        // reserved equivalent ($campaign is the NAME), so without this a
        // RevenueCat-sourced conversion could never join spend by campaign id.
        set("campaign_id", attribution.campaignId)
        set("adset_id", attribution.adsetId)
        set("ad_id", attribution.adId)
        set("placement", attribution.placement)
        set("site_source_name", attribution.siteSourceName)

        return attrs
    }

    // MARK: - App Update Tracking

    /// Track app update
    /// - Parameters:
    ///   - previousVersion: Previous app version
    ///   - currentVersion: Current app version
    public func trackAppUpdate(previousVersion: String, currentVersion: String) async {
        await track("app_update", eventData: [
            "previous_version": previousVersion,
            "current_version": currentVersion,
            "platform": "ios"
        ])
    }
    
    /// Track revenue event
    /// - Parameters:
    ///   - eventName: Name of the revenue event
    ///   - properties: Revenue properties (should include 'value' and 'currency')
    public func trackRevenue(_ eventName: String, properties: EventData? = nil) async {
        var revenueData = properties ?? [:]
        revenueData["event_type"] = "revenue"
        
        await track(eventName, eventData: revenueData)
    }
    
    // MARK: - SKAdNetwork Enhanced Methods
    
    /// Initialize Datalyr SDK with SKAdNetwork conversion value encoding
    /// - Parameters:
    ///   - config: SDK configuration
    ///   - template: SKAdNetwork conversion template ("ecommerce", "gaming", "subscription")
    public static func initializeWithSKAdNetwork(
        config: DatalyrConfig, 
        template: String = "ecommerce"
    ) async throws {
        try await shared.initialize(config: skadConfig(from: config, template: template))
    }

    /// The caller's config with only `skadTemplate` set. A copy, so every other field
    /// (existingUserHint, useServerTracking, and any added later) survives.
    internal static func skadConfig(from config: DatalyrConfig, template: String) -> DatalyrConfig {
        var skadConfig = config
        skadConfig.skadTemplate = template
        return skadConfig
    }
    
    /// Track event with automatic SKAdNetwork conversion value encoding
    /// - Parameters:
    ///   - event: Event name
    ///   - eventData: Event properties
    public func trackWithSKAdNetwork(
        _ event: String, 
        eventData: EventData? = nil
    ) async {
        // Existing tracking (keep this exactly as-is)
        await track(event, eventData: eventData)

        // NEW: Automatic SKAdNetwork encoding with SKAN 4.0 support
        guard let encoder = conversionEncoder else {
            // Debug only, once per process: trackPurchase / trackSubscription land here
            // in every app without SKAdNetwork, where no template is the normal setup.
            if !warnedMissingSkadTemplate {
                warnedMissingSkadTemplate = true
                debugLog("skadTemplate not set — SKAdNetwork conversion values are disabled. Set DatalyrConfig.skadTemplate ('ecommerce' | 'gaming' | 'subscription')")
            }
            return
        }

        // Use SKAN 4.0 encoding to get fine value, coarse value, and lock window
        let result = encoder.encodeWithSKAN4(event: event, properties: eventData)

        if result.fineValue > 0 {
            #if os(iOS)
            // route through the single guarded updater (UnifiedAttributionTracker)
            // instead of calling SKAdNetwork.updatePostbackConversionValue directly. That
            // updater persists a cross-launch high-water (fine + coarse + locked) and only
            // sends strict increases, so a later low-funnel event (view_item fine 8) can't
            // downgrade an earlier higher value (begin_checkout fine 32) — SKAN 4 permits
            // decreasing values but the SDK must not. (Encoder bit schema unchanged.)
            let applied = await UnifiedAttributionTracker.shared.updateConversionValue(
                fineValue: result.fineValue,
                coarseValue: result.coarseValue,
                lockWindow: result.lockWindow
            )
            if applied {
                notifyDelegateOfConversionUpdate(fineValue: result.fineValue, coarseValue: result.coarseValue)
            }
            if config?.debug == true {
                if applied {
                    debugLog("SKAdNetwork conversion value updated - fine: \(result.fineValue), coarse: \(result.coarseValue), lock: \(result.lockWindow) for event: \(event)", data: eventData)
                } else {
                    debugLog("SKAdNetwork conversion value not applied (not higher than persisted high-water, or window locked) for event: \(event)")
                }
            }
            #else
            if config?.debug == true {
                debugLog("SKAdNetwork only available on iOS")
            }
            #endif
        } else if config?.debug == true {
            debugLog("No conversion value generated for event: \(event)")
        }
    }
    
    /// Track purchase with automatic revenue encoding
    /// - Parameters:
    ///   - value: Purchase value
    ///   - currency: Currency code (default: "USD")
    ///   - productId: Product identifier (optional)
    public func trackPurchase(
        value: Double,
        currency: String = "USD",
        productId: String? = nil
    ) async {
        var properties: EventData = [
            "revenue": value,
            "currency": currency
        ]
        if let productId = productId {
            properties["product_id"] = productId
        }

        await trackWithSKAdNetwork("purchase", eventData: properties)
    }
    
    /// Track subscription with automatic revenue encoding
    /// - Parameters:
    ///   - value: Subscription value
    ///   - currency: Currency code (default: "USD")
    ///   - plan: Subscription plan (optional)
    public func trackSubscription(
        value: Double,
        currency: String = "USD",
        plan: String? = nil
    ) async {
        var properties: EventData = [
            "revenue": value,
            "currency": currency
        ]
        if let plan = plan {
            properties["plan"] = plan
        }

        await trackWithSKAdNetwork("subscribe", eventData: properties)
    }

    // MARK: - Standard E-commerce Events

    /// Track add to cart event
    /// - Parameters:
    ///   - value: Cart item value
    ///   - currency: Currency code (default: "USD")
    ///   - productId: Product identifier
    ///   - productName: Product name (optional)
    public func trackAddToCart(
        value: Double,
        currency: String = "USD",
        productId: String? = nil,
        productName: String? = nil
    ) async {
        var properties: EventData = [
            "value": value,
            "currency": currency
        ]
        if let productId = productId { properties["product_id"] = productId }
        if let productName = productName { properties["product_name"] = productName }

        await trackWithSKAdNetwork("add_to_cart", eventData: properties)
    }

    /// Track view content/product event
    /// - Parameters:
    ///   - contentId: Content or product ID
    ///   - contentName: Content or product name
    ///   - contentType: Type of content (default: "product")
    ///   - value: Value of the content (optional)
    ///   - currency: Currency code (optional)
    public func trackViewContent(
        contentId: String? = nil,
        contentName: String? = nil,
        contentType: String = "product",
        value: Double? = nil,
        currency: String? = nil
    ) async {
        var properties: EventData = ["content_type": contentType]
        if let contentId = contentId { properties["content_id"] = contentId }
        if let contentName = contentName { properties["content_name"] = contentName }
        if let value = value { properties["value"] = value }
        if let currency = currency { properties["currency"] = currency }

        await track("view_content", eventData: properties)
    }

    /// Track initiate checkout event
    /// - Parameters:
    ///   - value: Checkout value
    ///   - currency: Currency code (default: "USD")
    ///   - numItems: Number of items in cart
    ///   - productIds: Array of product IDs in cart
    public func trackInitiateCheckout(
        value: Double,
        currency: String = "USD",
        numItems: Int? = nil,
        productIds: [String]? = nil
    ) async {
        var properties: EventData = [
            "value": value,
            "currency": currency
        ]
        if let numItems = numItems { properties["num_items"] = numItems }
        if let productIds = productIds { properties["product_ids"] = productIds }

        await trackWithSKAdNetwork("initiate_checkout", eventData: properties)
    }

    /// Track complete registration event
    /// - Parameter method: Registration method (e.g., "email", "facebook", "google")
    public func trackCompleteRegistration(method: String? = nil) async {
        var properties: EventData = [:]
        if let method = method { properties["method"] = method }

        await trackWithSKAdNetwork("complete_registration", eventData: properties)
    }

    /// Track search event
    /// - Parameters:
    ///   - query: Search query string
    ///   - resultIds: Array of result product IDs (optional)
    public func trackSearch(query: String, resultIds: [String]? = nil) async {
        var properties: EventData = ["query": query]
        if let resultIds = resultIds { properties["result_ids"] = resultIds }

        await track("search", eventData: properties)
    }

    /// Track lead/contact form submission
    /// - Parameters:
    ///   - value: Lead value (optional)
    ///   - currency: Currency code (optional)
    public func trackLead(value: Double? = nil, currency: String? = nil) async {
        var properties: EventData = [:]
        if let value = value { properties["value"] = value }
        if let currency = currency { properties["currency"] = currency }

        await trackWithSKAdNetwork("lead", eventData: properties)
    }

    /// Track add payment info event
    /// - Parameter success: Whether payment info was added successfully
    public func trackAddPaymentInfo(success: Bool = true) async {
        await track("add_payment_info", eventData: ["success": success])
    }

    // MARK: - Conversion Value

    /// Get current conversion value for testing
    /// - Parameters:
    ///   - event: Event name
    ///   - properties: Event properties
    /// - Returns: Conversion value (0-63) or nil if encoder not initialized
    public func getConversionValue(for event: String, properties: EventData? = nil) -> Int? {
        return conversionEncoder?.encode(event: event, properties: properties)
    }
    
    // MARK: - Static Convenience Methods
    
    /// Track event with automatic SKAdNetwork conversion value encoding (static)
    public static func trackWithSKAdNetwork(
        _ event: String,
        eventData: EventData? = nil
    ) async {
        await shared.trackWithSKAdNetwork(event, eventData: eventData)
    }
    
    /// Track purchase with automatic revenue encoding (static)
    public static func trackPurchase(
        value: Double,
        currency: String = "USD",
        productId: String? = nil
    ) async {
        await shared.trackPurchase(value: value, currency: currency, productId: productId)
    }
    
    /// Track subscription with automatic revenue encoding (static)
    public static func trackSubscription(
        value: Double,
        currency: String = "USD",
        plan: String? = nil
    ) async {
        await shared.trackSubscription(value: value, currency: currency, plan: plan)
    }

    /// Track add to cart (static)
    public static func trackAddToCart(
        value: Double,
        currency: String = "USD",
        productId: String? = nil,
        productName: String? = nil
    ) async {
        await shared.trackAddToCart(value: value, currency: currency, productId: productId, productName: productName)
    }

    /// Track view content (static)
    public static func trackViewContent(
        contentId: String? = nil,
        contentName: String? = nil,
        contentType: String = "product",
        value: Double? = nil,
        currency: String? = nil
    ) async {
        await shared.trackViewContent(contentId: contentId, contentName: contentName, contentType: contentType, value: value, currency: currency)
    }

    /// Track initiate checkout (static)
    public static func trackInitiateCheckout(
        value: Double,
        currency: String = "USD",
        numItems: Int? = nil,
        productIds: [String]? = nil
    ) async {
        await shared.trackInitiateCheckout(value: value, currency: currency, numItems: numItems, productIds: productIds)
    }

    /// Track complete registration (static)
    public static func trackCompleteRegistration(method: String? = nil) async {
        await shared.trackCompleteRegistration(method: method)
    }

    /// Track search (static)
    public static func trackSearch(query: String, resultIds: [String]? = nil) async {
        await shared.trackSearch(query: query, resultIds: resultIds)
    }

    /// Track lead (static)
    public static func trackLead(value: Double? = nil, currency: String? = nil) async {
        await shared.trackLead(value: value, currency: currency)
    }

    /// Track add payment info (static)
    public static func trackAddPaymentInfo(success: Bool = true) async {
        await shared.trackAddPaymentInfo(success: success)
    }

    /// Get conversion value for testing (static)
    public static func getConversionValue(for event: String, properties: EventData? = nil) -> Int? {
        return shared.getConversionValue(for: event, properties: properties)
    }
    
    // MARK: - Private Methods
    
    /// Create event payload from event data
    private func createEventPayload(eventName: String, eventData: EventData?,
                                    as earlier: EventIdentity? = nil,
                                    replacing: EventData = [:]) async -> EventPayload {
        // honor a caller-supplied idempotency key. A non-empty String eventData["event_id"]
        // becomes the WIRE eventId (the source's dedup key — e.g. a Stripe/RevenueCat webhook
        // event id, so a client that double-tracks a purchase alongside a server webhook has a
        // deterministic dedup key), mirroring the Node SDK's resolveEventId. It's stripped from
        // properties so it isn't duplicated. Anything else → a fresh UUID (unchanged).
        let callerEventId: String? = {
            if let raw = eventData?["event_id"] as? String,
               !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return raw }
            return nil
        }()
        let eventId = callerEventId ?? generateUUID()
        let timestamp = DateFormatter.iso8601.string(from: Date())
        let deviceContext = await createDeviceContext()
        let user = earlier ?? currentIdentity

        var enrichedEventData = eventData ?? [:]
        if callerEventId != nil { enrichedEventData.removeValue(forKey: "event_id") }

        // Add standard properties
        enrichedEventData["platform"] = "ios"
        enrichedEventData["anonymous_id"] = user.anonymousId  // Include for attribution
        enrichedEventData["sdk_version"] = DatalyrVersion.current
        enrichedEventData["schema_version"] = 1  // versioned-envelope stamp (see web SDK)
        // Every event sent while the current user id is the app's
        // pre-login id says so, so the server can convert it once into the real account.
        // The SDK alone sets this key: a caller-supplied value is always dropped (it would
        // let any track() claim a signed-in user is a guest).
        enrichedEventData.removeValue(forKey: Self.provisionalMarkerKey)
        if user.provisional, user.userId != nil {
            enrichedEventData[Self.provisionalMarkerKey] = true
        }

        // App info from Bundle
        let bundle = Bundle.main
        enrichedEventData["app_name"] = bundle.infoDictionary?["CFBundleDisplayName"] as? String
            ?? bundle.infoDictionary?["CFBundleName"] as? String ?? ""
        enrichedEventData["app_version"] = getAppVersion()
        enrichedEventData["app_build"] = getAppBuildNumber()
        enrichedEventData["app_namespace"] = bundle.bundleIdentifier ?? ""

        // Device info
        #if canImport(UIKit)
        // Read through a synchronous helper: a direct UIKit read here (an async function)
        // would wait for the main thread. See readUIKitDeviceValues().
        let uikit = readUIKitDeviceValues()
        enrichedEventData["os_version"] = uikit.osVersion
        enrichedEventData["device_model"] = getDeviceModelName()
        enrichedEventData["idfv"] = uikit.idfv

        enrichedEventData["screen_width"] = uikit.screenWidth
        enrichedEventData["screen_height"] = uikit.screenHeight
        enrichedEventData["screen_density"] = uikit.screenScale
        #else
        enrichedEventData["os_version"] = ProcessInfo.processInfo.operatingSystemVersionString
        #endif

        // Locale, timezone, carrier
        enrichedEventData["locale"] = Locale.current.identifier
        enrichedEventData["timezone"] = TimeZone.current.identifier
        enrichedEventData["carrier"] = getCarrierName()

        // ISO-3166-1 alpha-2 country derived from the device locale. For users
        // who skip a web prelander entirely (no web→app bridge to inherit geo
        // from), this is the only zero-config country signal. Prefer Locale.region.identifier
        // (iOS 16+ canonical API); fall back to parsing Locale.current.identifier
        // ("en_US" → "US") for older OS versions.
        if let country = currentCountryCode() {
            enrichedEventData["country"] = country
        }

        // Persisted attribution (click ids, UTMs, lyr) rides on EVERY event —
        // as in the React Native SDK. Without
        // this, campaign context would exist only on app_install. Caller-supplied eventData (already in
        // enrichedEventData) WINS on key collision — attribution must never
        // clobber an explicit property like track("purchase",
        // ["utm_source": "push"]).
        // ONE snapshot of the advertiser data per payload, so the alart gate, the IDFA and
        // att_status below all agree even if the ATT status changes mid-build.
        let advertiserSnapshot = cachedAdvertiserData
        // What is stored now belongs to the current identity, not to an earlier one.
        if eventName != Self.existingUserFirstLaunchEvent, earlier == nil, let attribution = attributionManager?.getAttributionData() {
            // App-user ids (AppLovin `alart`) ride only app_install / $deep_link, and only with
            // ATT authorized; never every event.
            let attAuthorized = AttributionData.isTrackingAuthorized(attStatus: advertiserSnapshot?["att_status"])
            for (key, value) in attribution.eventProperties(for: eventName, trackingAuthorized: attAuthorized)
                where enrichedEventData[key] == nil {
                enrichedEventData[key] = value
            }
        }

        // Apple Search Ads attribution if available
        if !existingUserInstall, let asaData = platformIntegrationManager?.getAppleSearchAdsData() {
            enrichedEventData.merge(asaData) { (_, new) in new }
        }

        // Advertiser data (IDFA, ATT status) for server-side postback
        // Uses cached data — refreshed at init and on ATT change
        if let advertiserData = advertiserSnapshot {
            enrichedEventData["advertiser_data"] = advertiserData
            // Key fields at root level too
            if let idfa = advertiserData["idfa"] as? String {
                enrichedEventData["idfa"] = idfa
            }
            if let attStatus = advertiserData["att_status"] {
                enrichedEventData["att_status"] = attStatus
            }
            if let trackingAuthorized = advertiserData["tracking_authorized"] {
                enrichedEventData["advertiser_tracking_enabled"] = trackingAuthorized
            }
        }

        // Final ATT gate for app-user ids from ANY source (install merge, $deep_link URL params,
        // the web-match response, caller properties): without ATT authorization they are not
        // sent. They stay persisted on the device. Same cached status that gates the IDFA, so
        // an event carrying alart always carries the IDFA when one exists and routes to the
        // ATT tracking domain.
        AttributionData.removeAppUserIds(from: &enrichedEventData,
                                         unlessAttStatus: advertiserSnapshot?["att_status"])

        enrichedEventData.merge(replacing) { _, new in new }

        let workspaceIdValue = config?.workspaceId ?? ""
        return EventPayload(
            workspaceId: workspaceIdValue.isEmpty ? "ios_sdk" : workspaceIdValue,
            visitorId: user.visitorId,
            anonymousId: user.anonymousId,  // Include persistent anonymous ID
            sessionId: user.sessionId,
            eventId: eventId,
            eventName: eventName,
            eventData: enrichedEventData,
            deviceContext: deviceContext,
            source: "mobile_app",
            timestamp: timestamp,
            userId: user.userId,
            userProperties: user.userProperties.isEmpty ? nil : user.userProperties
        )
    }
    
    /// Wire key of the provisional marker.
    internal static let provisionalMarkerKey = "$provisional_user_id"

    /// Persisted provisional flag, bound to the user id it was written for:
    /// `provisional:<first 16 hex of SHA-256(exact user id)>`. No raw id at rest twice.
    internal static func provisionalFlag(for userId: String) -> String {
        let digest = SHA256.hash(data: Data(userId.utf8))
        return "provisional:" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Load persisted user data
    private func loadPersistedUserData() async {
        if let userId = await DatalyrStorage.shared.getString(StorageKeys.userId) {
            // The flag counts only when it was written for THIS user id. A build without
            // the flag (downgrade to ≤ 2.1.18) that signs in a real user rewrites userId and
            // leaves the flag behind; a kill between the two writes can do the same. Both
            // leave a flag for another id → signed in, never provisional. A bare boolean
            // (no build writes one) is not a match either.
            let flag = await DatalyrStorage.shared.getString(StorageKeys.userIdProvisional)
            setCurrentUser(userId, provisional: flag == Self.provisionalFlag(for: userId))
        }
        
        if let properties = await DatalyrStorage.shared.getData(StorageKeys.userProperties) {
            do {
                if let dict = try JSONSerialization.jsonObject(with: properties) as? UserProperties {
                    userProperties = dict
                }
            } catch {
                errorLog("Failed to load user properties", error: error)
            }
        }
    }
    
    /// Persist user data
    private func persistUserData() async {
        let user = currentUserSnapshot
        if let userId = user.id {
            if user.provisional {
                // Flag first: a kill between the writes leaves a flag bound to the new id
                // next to the old id, which then reads as signed in (the safe side).
                await DatalyrStorage.shared.setString(StorageKeys.userIdProvisional, value: Self.provisionalFlag(for: userId))
                await DatalyrStorage.shared.setString(StorageKeys.userId, value: userId)
            } else {
                // Id first: a kill between the writes leaves a flag for the previous id,
                // which does not match the new one.
                await DatalyrStorage.shared.setString(StorageKeys.userId, value: userId)
                await DatalyrStorage.shared.removeValue(StorageKeys.userIdProvisional)
            }
        }
        
        if !userProperties.isEmpty {
            // JSONSerialization raises an uncatchable NSException for non-JSON
            // values (Date/URL/UUID), which identify(userId, properties: ["d": Date()])
            // routinely passes — that would crash the HOST APP. Sanitize to a JSON-safe
            // shape first (matching the wire representation), never call the raw dict.
            let jsonSafe = JSONSerialization.isValidJSONObject(userProperties)
                ? userProperties
                : sanitizeForJSONObject(userProperties)
            guard JSONSerialization.isValidJSONObject(jsonSafe) else {
                errorLog("User properties not JSON-serializable after sanitization; skipping persist")
                return
            }
            do {
                let data = try JSONSerialization.data(withJSONObject: jsonSafe)
                await DatalyrStorage.shared.setData(StorageKeys.userProperties, value: data)
            } catch {
                errorLog("Failed to persist user properties", error: error)
            }
        }
    }
    
    /// An existing user's first launch of a build with the SDK: not an install, and it
    /// carries no click ids, UTMs or Search Ads data (an old install's, not this launch's).
    static let existingUserFirstLaunchEvent = "$sdk_first_launch_existing"

    /// Test seam: where the first-launch install signals come from.
    static var installSignalsProvider: () async -> InstallSignals = { await DeviceInstallSignals.read() }

    /// The first-launch classification: the stored one when a previous launch decided it
    /// (a kill before app_install was enqueued must not reclassify), a fresh one when the
    /// install was never tracked, nil once it has been.
    func resolveInstallClassification(config: DatalyrConfig) async -> InstallClassification? {
        let storage = DatalyrStorage.shared
        if await storage.getString("datalyr_app_install_tracked") != nil { return nil }
        if let data = await storage.getData(StorageKeys.installClass),
           let stored = try? JSONDecoder().decode(InstallClassification.self, from: data) {
            return stored
        }
        let classification = InstallClassifier.classify(await Self.installSignalsProvider(), hint: config.existingUserHint?())
        if let data = try? JSONEncoder().encode(classification) {
            await storage.setData(StorageKeys.installClass, value: data)
        }
        debugLog("First SDK launch classified", data: classification.eventProperties)
        return classification
    }

    /// Check and track app install
    private func checkAndTrackInstall() async {
        let isFirstLaunch = await DatalyrStorage.shared.getString("datalyr_app_install_tracked") == nil
        
        if isFirstLaunch {
            let installTime = DateFormatter.iso8601.string(from: Date())
            let classification = installClassification
                ?? InstallClassification(type: .unknown, method: "none", priorInstallAge: nil, originalAppVersion: nil)

            if classification.type == .existingUser {
                // Not an install: an existing user's first launch of a build with the SDK. Its
                // own event, so no install rule, count or export picks it up; no click ids or
                // install attribution (an old install's click is not this launch's).
                var data: EventData = [
                    "platform": "ios",
                    "sdk_version": DatalyrVersion.current,
                    "first_sdk_launch_time": installTime
                ]
                data.merge(classification.eventProperties) { (_, new) in new }
                await track(Self.existingUserFirstLaunchEvent, eventData: data)
                await DatalyrStorage.shared.setString("datalyr_app_install_tracked", value: installTime)
                await DatalyrStorage.shared.setBool(StorageKeys.existingUserInstall, value: true)
                await DatalyrStorage.shared.removeValue(StorageKeys.installClass)
                return
            }

            var installData: EventData = [
                "platform": "ios",
                "sdk_version": DatalyrVersion.current,
                "install_time": installTime
            ]

            // Add attribution data if available
            if let attribution = attributionManager?.trackInstall() {
                installData.merge(attribution.toDictionary(includingAppUserIds: true)) { (_, new) in new }
            }
            installData.merge(classification.eventProperties) { (_, new) in new }

            let searchAdsPending = platformIntegrationManager?.isAppleSearchAdsPending() == true
            await track("app_install", eventData: installData)
            if searchAdsPending {
                await DatalyrStorage.shared.setBool(StorageKeys.searchAdsEventOwed, value: true)
            }

            // mark install-tracked only AFTER app_install is durably enqueued. Writing
            // the flag first meant a crash/kill between the flag write and the enqueue lost
            // app_install permanently (install attribution — the single most valuable mobile
            // event). track() returns once the event is in the persisted/retried queue, so
            // ordering the flag after it makes a crash re-fire app_install next launch instead.
            await DatalyrStorage.shared.setString("datalyr_app_install_tracked", value: installTime)
            await DatalyrStorage.shared.removeValue(StorageKeys.installClass)
        }
    }
    
    /// Setup notification observers for app lifecycle
    private func setupNotificationObservers() {
        #if canImport(UIKit)
        // App will resign active
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        
        // App did become active
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        
        // App will terminate
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillTerminate),
            name: UIApplication.willTerminateNotification,
            object: nil
        )
        #endif
    }
    
    #if canImport(UIKit)
    @objc private func appWillResignActive() {
        flushInBackgroundTime(name: "datalyr.resign.flush")
    }

    /// Flushes inside background time, so iOS does not suspend the app in the middle of a send.
    /// Events are already saved, so anything not sent here goes out later.
    private func flushInBackgroundTime(name: String) {
        let time = Self.backgroundTime(named: name)
        Task {
            await flush()
            time.end()
        }
    }

    /// Not async on purpose: an async function would wait for the main thread here.
    /// See readUIKitDeviceValues().
    private static func backgroundTime(named name: String, onExpiry: @escaping () -> Void = {}) -> BackgroundTime {
        BackgroundTime(
            begin: { UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: $0).rawValue },
            end: {
                let id = UIBackgroundTaskIdentifier(rawValue: $0)
                if id != .invalid { UIApplication.shared.endBackgroundTask(id) } // .invalid: iOS gave no time
            },
            onExpiry: onExpiry
        )
    }
    
    @objc private func appDidBecomeActive() {
        // Refresh session if needed
        Task {
            await refreshSessionIfNeeded()
        }

        // Apps often call ATTrackingManager.requestTrackingAuthorization themselves rather
        // than through the SDK, and the prompt makes the app resign/become active. Re-read
        // the status here so events carry it, and re-run the deferred lookup if tracking was
        // just allowed after the server declined it for lack of ATT.
        refreshATTOnForeground()

        // A lookup that failed is asked again now that the user is back.
        Task { await askAgainIfLookupFailed() }
    }
    
    @objc private func appWillTerminate() {
        flushInBackgroundTime(name: "datalyr.terminate.flush")
    }
    #endif
    
    /// Refresh session if timeout exceeded
    private func refreshSessionIfNeeded() async {
        let sessionTimeout: TimeInterval = 30 * 60 // 30 minutes
        let now = Date().timeIntervalSince1970
        
        if let lastTimestamp = await DatalyrStorage.shared.getDouble(StorageKeys.sessionTimestamp) {
            if now - lastTimestamp > sessionTimeout {
                sessionId = await refreshSessionId()
                autoEventsManager?.updateSessionId(sessionId)  // keep auto-events session in lockstep
                debugLog("Session refreshed due to timeout")
            }
        }
    }
    
    /// Cleanup resources
    private func cleanup() {
        NotificationCenter.default.removeObserver(self)
        networkReturn.stop()
        eventQueue?.destroy()
    }
}

// MARK: - Auto Events Tracking Delegate

extension DatalyrSDK: AutoEventsTrackingDelegate {
    func trackEvent(_ eventName: String, properties: EventData?) {
        Task {
            await track(eventName, eventData: properties)
        }
    }

    /// AutoEventsManager minted a new session id (post-timeout foreground). Adopt
    /// it as the SDK's own session id so event payloads + context.session_id stay in lockstep
    /// with session_start/session_end, instead of the event stream running under a stale id.
    func autoEventsDidRotateSession(to newSessionId: String) {
        guard sessionId != newSessionId else { return }
        sessionId = newSessionId
        debugLog("SDK session id adopted from auto-events rotation", data: ["sessionId": newSessionId])
    }
}

// MARK: - Attribution Data Extension

extension AttributionData {
    /// The persisted attribution attached to `eventName`: every key except the app-user ids,
    /// which only `appUserIdEvents` carry, and only when ATT is authorized.
    func eventProperties(for eventName: String, trackingAuthorized: Bool) -> [String: Any] {
        return toDictionary(includingAppUserIds: trackingAuthorized
                            && AttributionData.appUserIdEvents.contains(eventName))
    }

    /// - Parameter includingAppUserIds: include `AttributionData.appUserIdKeys` (`alart`). Only
    ///   for the events in `AttributionData.appUserIdEvents`; general events never carry them.
    func toDictionary(includingAppUserIds: Bool = false) -> [String: Any] {
        // Mirror reflection emitted the Swift property names (utmSource,
        // liClickId, installTime), but the wire contract is the
        // snake_case CodingKeys (utm_source, li_click_id, install_time) — so
        // every multi-word key landed camelCase and was read by nothing.
        // Encode through Codable so the dictionary carries exactly the
        // persisted/JSON key names. Value filter unchanged from the Mirror
        // version: non-empty strings only (numeric internals like
        // attribution_captured_at are SDK bookkeeping and stay off the wire).
        // A legacy `li_click_id` goes out as `li_fat_id` (the server reads only the latter).
        var current = self
        current.migrateLegacyClickIds()
        guard let data = try? JSONEncoder().encode(current),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let raw = obj as? [String: Any] else { return [:] }
        let filtered = includingAppUserIds ? raw : raw.filter { !AttributionData.appUserIdKeys.contains($0.key) }
        return filtered.compactMapValues { value -> Any? in
            if let s = value as? String { return s.isEmpty ? nil : s }
            return nil
        }
    }
}

// MARK: - SDK Errors

public enum DatalyrError: Error, LocalizedError {
    case notInitialized
    case invalidConfiguration(String)
    case trackingFailed(String)
    
    public var errorDescription: String? {
        switch self {
        case .notInitialized:
            return "SDK not initialized"
        case .invalidConfiguration(let message):
            return "Invalid configuration: \(message)"
        case .trackingFailed(let message):
            return "Tracking failed: \(message)"
        }
    }
}
