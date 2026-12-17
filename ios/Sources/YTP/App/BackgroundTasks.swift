#if os(iOS)
import BackgroundTasks
import Foundation
import UIKit
import YTPCore

/// BGTaskScheduler registration, the foreground catch-up pass and the daily Last.fm check (ARCHITECTURE 10).
/// Correctness never depends on these running: every launch and foreground runs the catch-up too.
enum BackgroundJobs {
    static let retry = "com.ytp.retry"
    static let lastfmSync = "com.ytp.lastfm-sync"
    static let cachePurge = "com.ytp.cache-purge"
    static let serverSync = "com.ytp.sync"
    static let backup = "com.ytp.backup"

    private final class TaskBox: @unchecked Sendable {
        let task: BGTask
        init(_ task: BGTask) { self.task = task }
    }

    /// Must run before `application(_:didFinishLaunchingWithOptions:)` returns.
    @MainActor static func register() {
        registerHandlers(BGTaskScheduler.shared)
    }

    /// BGTaskScheduler runs the launch handlers on a background queue (`using: nil`) and the handler type isn't
    /// `@Sendable`: closures written in a @MainActor function would be inferred main-actor isolated and trap
    /// (`_dispatch_assert_queue_fail`) when iOS launches the task. Written here, nonisolated, they only start a
    /// main-actor `Task` (`run`).
    nonisolated private static func registerHandlers(_ scheduler: BGTaskScheduler) {
        scheduler.register(forTaskWithIdentifier: retry, using: nil) { task in
            run(task, reschedule: { scheduleRetry() }) { env in await env.data.reporter.retryPending() }
        }
        scheduler.register(forTaskWithIdentifier: lastfmSync, using: nil) { task in
            run(task, reschedule: { scheduleLastfm() }) { env in await runLastfmDaily(env) }
        }
        scheduler.register(forTaskWithIdentifier: cachePurge, using: nil) { task in
            run(task, reschedule: { scheduleCachePurge() }) { env in await purgeCaches(env) }
        }
        scheduler.register(forTaskWithIdentifier: serverSync, using: nil) { task in
            // Probe and sync, no new cache transfers.
            run(task, reschedule: { scheduleServerSync() }) { env in await env.sync.setForeground(false); await env.sync.trigger(.background) }
        }
        scheduler.register(forTaskWithIdentifier: backup, using: nil) { task in
            run(task, reschedule: { scheduleBackup() }) { _ in await BackupManager.shared.autoBackupIfDue() }
        }
    }

    private static func run(_ task: BGTask, reschedule: @escaping @Sendable () -> Void,
                            body: @escaping @MainActor @Sendable (AppEnvironment) async -> Void) {
        let box = TaskBox(task)
        let work = Task { @MainActor in
            reschedule()
            await body(AppEnvironment.shared)
            box.task.setTaskCompleted(success: !Task.isCancelled)
        }
        task.expirationHandler = { work.cancel() }
    }

    static func scheduleAll() {
        scheduleRetry()
        scheduleLastfm()
        scheduleCachePurge()
        scheduleServerSync()
        scheduleBackup()
    }

    /// Daily automatic backup (a processing task, so iOS can give it a longer window); only when the user turned it on.
    static func scheduleBackup() {
        guard UserDefaults.standard.bool(forKey: "backup.auto") else { return }
        let r = BGProcessingTaskRequest(identifier: backup)
        r.requiresNetworkConnectivity = false
        r.requiresExternalPower = false
        r.earliestBeginDate = Date(timeIntervalSinceNow: 24 * 3600)
        try? BGTaskScheduler.shared.submit(r)
    }

    static func scheduleServerSync() {
        let r = BGAppRefreshTaskRequest(identifier: serverSync)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    static func scheduleRetry() {
        let r = BGAppRefreshTaskRequest(identifier: retry)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 3 * 3600)
        try? BGTaskScheduler.shared.submit(r)
    }

    static func scheduleLastfm() {
        let r = BGProcessingTaskRequest(identifier: lastfmSync)
        r.requiresNetworkConnectivity = true
        r.earliestBeginDate = Date(timeIntervalSinceNow: 24 * 3600)
        try? BGTaskScheduler.shared.submit(r)
    }

    static func scheduleCachePurge() {
        let r = BGProcessingTaskRequest(identifier: cachePurge)
        r.requiresExternalPower = false
        r.earliestBeginDate = Date(timeIntervalSinceNow: 12 * 3600)
        try? BGTaskScheduler.shared.submit(r)
    }

    /// Foreground catch-up: purge caches, retry pending reports, the daily Last.fm check, the cookie refresh.
    @MainActor static func foreground() async {
        let env = AppEnvironment.shared
        await purgeCaches(env)
        await env.data.reporter.retryPending()
        await runLastfmDaily(env)
        await CookieRefresher.shared.refreshIfDue(model: env.model)
        await env.model.refreshStatus()
    }

    /// Audio-cache purge plus the hourly purge of response-cache entries expired more than a week ago
    /// (stale ones are the error fallback; the same table backs the YouTube client).
    @MainActor static func purgeCaches(_ env: AppEnvironment) async {
        await env.audioCache.purge()
        let now = env.clockNow()
        let last = env.store.settings.int("response_cache_last_purge") ?? 0
        guard now - last >= 3600 else { return }
        env.store.settings.set("response_cache_last_purge", int: now)
        env.store.responseCache.purge(before: now - 7 * 86_400)
    }

    /// Daily scrobbling-service loves syncs: checks every connected target's 24 h interval and saved mode.
    @MainActor static func runLastfmDaily(_ env: AppEnvironment) async {
        await env.data.imports.runDailyScrobbleSyncsIfDue()
    }
}

extension AppEnvironment {
    func clockNow() -> Int { Int(Date().timeIntervalSince1970) }
}
#endif
