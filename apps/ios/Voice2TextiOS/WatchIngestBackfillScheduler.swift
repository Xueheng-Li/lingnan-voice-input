import Foundation
#if os(iOS)
import BackgroundTasks
import os.log

/// R7 system-idle backfill. Registers + schedules a BGProcessingTask that runs
/// the WatchIngestReconciler when pending Watch captures exist. This is the
/// belt-and-suspenders to the scenePhase reconciler: even if the user never
/// foregrounds the app again, the system eventually completes the AI step.
enum WatchIngestBackfillScheduler {

    static let identifier = "com.example.lingnanvoice.ios.watchIngestBackfill"
    private static let log = Logger(subsystem: "com.example.lingnanvoice.ios", category: "WatchBackfill")

    /// MUST be called on the launch path, before the app finishes launching, or
    /// BGTaskScheduler raises NSInternalInconsistencyException. Called from
    /// Voice2TextiOSApp.init(). Register once per launch.
    static func registerLaunchHandler() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let task = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(task)
        }
        log.notice("registered BGProcessingTask \(identifier, privacy: .public)")
    }

    /// Submit a request iff there is pending Watch-origin work. Cheap storage-only
    /// check. Safe to call repeatedly (cancels+resubmits the pending request).
    static func scheduleBackfillIfNeeded() {
        guard WatchIngestReconciler.shared.hasPendingWork() else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true     // ASR + LLM need network
        request.requiresExternalPower = false          // run on battery; LLM is short-ish
        // No earliestBeginDate → system decides (typically when idle/charging).
        do {
            try BGTaskScheduler.shared.submit(request)
            log.notice("submitted backfill request")
        } catch {
            // .notPermitted in Simulator, or .tooManyPendingTaskRequests — non-fatal.
            log.error("submit failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// BGProcessingTask handler. Runs one reconcile pass inside a Swift Task; the
    /// expiration handler cancels it; always setTaskCompleted + reschedule.
    private static func handle(_ task: BGProcessingTask) {
        log.notice("backfill task started")
        let work = Task {
            let attempted = await WatchIngestReconciler.shared.reconcile()
            log.notice("backfill reconcile attempted=\(attempted)")
            // If still pending (e.g. expired mid-pass last time), queue another.
            scheduleBackfillIfNeeded()
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            // System is reclaiming time. Cancel cooperatively; the reconciler stops
            // at the next item boundary leaving a consistent, retryable state.
            log.notice("backfill expiration — cancelling")
            work.cancel()
            scheduleBackfillIfNeeded()       // ensure a follow-up is queued
            task.setTaskCompleted(success: false)
        }
    }
}
#endif
