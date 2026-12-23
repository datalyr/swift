import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Auto Events Tracking Delegate

/// Protocol for auto events to communicate with the main SDK.
/// Screen view events are now fired by the SDK's `screen()` method directly;
/// the auto-events manager only uses `trackEvent` for lifecycle events
/// (session_start, session_end, screen_end, app lifecycle, etc.).
internal protocol AutoEventsTrackingDelegate: AnyObject {
    func trackEvent(_ eventName: String, properties: EventData?)
    /// Called when AutoEventsManager mints a NEW session id (e.g. after an inactivity
    /// timeout fires session_end and the app foregrounds). The SDK stamps every event
    /// payload + context.session_id with ITS sessionId, so without this reverse-sync the
    /// SDK would keep emitting the old id while session_start carried the new one.
    func autoEventsDidRotateSession(to sessionId: String)
}

// MARK: - Auto Events Manager

/// Manages automatic event tracking for sessions, screen views, and app lifecycle
internal class AutoEventsManager {
    private weak var trackingDelegate: AutoEventsTrackingDelegate?
    private let config: AutoEventConfig
    private let storage = DatalyrStorage.shared
    
    // Session tracking
    @Locked private var currentSession: SessionData?
    // DispatchSourceTimer (not Timer): initializeSessionTracking / updateSessionActivity run
    // on Swift-concurrency cooperative-pool threads with no running RunLoop, so a
    // Timer.scheduledTimer registered there would NEVER fire (the same class of bug fixed in
    // DatalyrEventQueue). A dispatch-source timer on a dedicated serial queue fires
    // regardless of any run loop, and can be (re)scheduled/cancelled from any thread.
    @Locked private var sessionTimer: DispatchSourceTimer?
    private let sessionTimerQueue = DispatchQueue(label: "com.datalyr.session-timer")
    @Locked private var lastActivityTime = Date()
    @Locked private var isInitialized = false
    
    // Screen tracking
    @Locked private var currentScreen: String?
    @Locked private var previousScreen: String?
    @Locked private var screenStartTime: Date?
    
    // App version tracking
    @Locked private var lastTrackedVersion: String?
    
    init(trackingDelegate: AutoEventsTrackingDelegate, config: AutoEventConfig) {
        self.trackingDelegate = trackingDelegate
        self.config = config
    }
    
    // MARK: - Initialization
    
    /// Initialize auto events tracking
    func initialize() async {
        debugLog("Initializing auto events manager...")

        // Load last tracked version for update detection
        lastTrackedVersion = await storage.getString(StorageKeys.lastAppVersion)

        // Initialize session tracking FIRST (before observers)
        if config.trackSessions {
            await initializeSessionTracking()
        }

        // App update tracking removed — not needed for attribution analytics

        isInitialized = true

        // Set up lifecycle observers AFTER init is complete
        // so appDidBecomeActive doesn't fire duplicate session_start
        setupAppLifecycleObservers()

        debugLog("Auto events manager initialized")
    }
    
    // MARK: - Session Tracking
    
    /// Initialize session tracking
    private func initializeSessionTracking() async {
        let sessionId = await getOrCreateSessionId()
        let appVersion = getAppVersion()
        #if canImport(UIKit)
        let osVersion = readUIKitDeviceValues().osVersion  // sync read: no main-thread wait
        #else
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        #endif
        
        currentSession = SessionData(
            sessionId: sessionId,
            startTime: Date(),
            appVersion: appVersion,
            osVersion: osVersion
        )
        
        // getOrCreateSessionId() may have minted a brand-new session id (prior one
        // timed out). Push it back to the SDK so its event payloads / context.session_id
        // use the SAME id this session_start carries, instead of diverging.
        trackingDelegate?.autoEventsDidRotateSession(to: sessionId)

        // Track session start
        trackingDelegate?.trackEvent("session_start", properties: [
            "session_id": sessionId,
            "app_version": appVersion,
            "os_version": osVersion,
            "platform": "ios"
        ])

        // Start session timeout timer
        startSessionTimer()

        debugLog("Session tracking initialized", data: ["sessionId": sessionId])
    }
    
    /// Start (or restart) the session timeout timer. Dispatch-source based so it fires
    /// without a RunLoop, and safe to schedule/cancel across threads.
    private func startSessionTimer() {
        let timeout = config.sessionTimeoutMs / 1000
        let timer = DispatchSource.makeTimerSource(queue: sessionTimerQueue)
        timer.schedule(deadline: .now() + timeout, repeating: .never, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.handleSessionTimeout()
        }
        timer.resume()
        $sessionTimer.withLock { current in
            current?.cancel()
            current = timer
        }
    }
    
    /// Handle session timeout
    private func handleSessionTimeout() {
        // Taken and cleared in one step, so a session ends once.
        let ended: SessionData? = $currentSession.withLock { session in
            defer { session = nil }
            return session
        }
        guard let session = ended else { return }

        let sessionDuration = Date().timeIntervalSince(session.startTime)
        
        // Track session end
        trackingDelegate?.trackEvent("session_end", properties: [
            "session_id": session.sessionId,
            "session_duration": sessionDuration,
            "event_count": session.eventCount,
            "pageview": session.pageviewCount,
            "app_version": session.appVersion,
            "os_version": session.osVersion
        ])
        
        debugLog("Session ended due to timeout", data: ["duration": sessionDuration])
    }
    
    /// Keep the auto-events session id in lockstep with the SDK's session id.
    /// The SDK rotates its session on reset() and on a foreground timeout; without this,
    /// session_start/session_end and the pageview `session_id` enrichment kept emitting the
    /// stale init-time id while event payloads carried the new one.
    func updateSessionId(_ newSessionId: String) {
        guard let session = currentSession, session.sessionId != newSessionId else { return }
        currentSession?.sessionId = newSessionId
        debugLog("Auto-events session id synced", data: ["sessionId": newSessionId])
    }

    /// Update session activity
    private func updateSessionActivity() {
        let now = Date()
        lastActivityTime = now
        $currentSession.withLock { session in
            session?.lastActivityTime = now
            session?.eventCount += 1
        }
        
        // Reset session timer
        if config.trackSessions {
            startSessionTimer()
        }
    }
    
    // MARK: - Screen Tracking

    /// Update session counters and screen duration tracking for a screen view.
    /// The actual `pageview` event is fired by the SDK's `screen()` method —
    /// this only updates internal state to avoid double-firing.
    func recordScreenView(_ screenName: String) {
        guard config.trackScreenViews else { return }

        // remember the prior screen BEFORE overwriting, so getScreenViewEnrichment
        // reports a real previous_screen (it used to read currentScreen after this line
        // set it to the current screen, so previous_screen always equalled the current).
        self.previousScreen = self.currentScreen

        // Start new screen tracking
        self.currentScreen = screenName
        self.screenStartTime = Date()

        // Update session pageview count
        currentSession?.pageviewCount += 1

        updateSessionActivity()

        debugLog("Screen view recorded", data: ["screen": screenName])
    }

    /// Get session data to enrich a pageview event.
    /// Called AFTER `recordScreenView()` so pageview count is already incremented.
    func getScreenViewEnrichment() -> EventData? {
        guard let session = currentSession else { return nil }

        var enrichment: EventData = [
            "session_id": session.sessionId,
            "pageviews_in_session": session.pageviewCount
        ]

        if let previousScreen = self.previousScreen {
            enrichment["previous_screen"] = previousScreen
        }

        return enrichment
    }
    
    // MARK: - App Lifecycle Tracking
    
    /// Set up app lifecycle observers
    private func setupAppLifecycleObservers() {
        #if canImport(UIKit)
        // App did become active
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        
        // App will resign active
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        
        // App did enter background
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        
        // App will enter foreground
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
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
    @objc private func appDidBecomeActive() {
        // Resume session if needed
        if config.trackSessions && currentSession == nil && isInitialized {
            Task {
                await initializeSessionTracking()
            }
        }

        updateSessionActivity()
        debugLog("App became active")
    }

    @objc private func appWillResignActive() {
        debugLog("App will resign active")
    }

    @objc private func appDidEnterBackground() {
        debugLog("App entered background")
    }

    @objc private func appWillEnterForeground() {
        debugLog("App will enter foreground")
    }

    @objc private func appWillTerminate() {
        // End session on app terminate
        if let session = currentSession {
            let sessionDuration = Date().timeIntervalSince(session.startTime)

            trackingDelegate?.trackEvent("session_end", properties: [
                "session_id": session.sessionId,
                "session_duration": sessionDuration,
                "event_count": session.eventCount,
                "pageview": session.pageviewCount,
                "reason": "app_terminated"
            ])
        }

        debugLog("App will terminate")
    }
    #endif
    
    // MARK: - App Update Tracking
    
    // MARK: - Cleanup
    
    /// Clean up resources
    func destroy() {
        $sessionTimer.withLock { current in
            current?.cancel()
            current = nil
        }
        
        NotificationCenter.default.removeObserver(self)
        
        // End current session
        if let session = currentSession {
            let sessionDuration = Date().timeIntervalSince(session.startTime)
            
            trackingDelegate?.trackEvent("session_end", properties: [
                "session_id": session.sessionId,
                "session_duration": sessionDuration,
                "event_count": session.eventCount,
                "reason": "sdk_destroyed"
            ])
        }
        
        debugLog("Auto events manager destroyed")
    }
    
    deinit {
        destroy()
    }
} 