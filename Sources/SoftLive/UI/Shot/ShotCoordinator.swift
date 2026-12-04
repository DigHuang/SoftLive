import AppKit
import Observation

/// Bridges `ShotController` state to on-demand Shot screenshot and recording windows/panels without
/// leaking UI types into `Shot/`. Keeps zero windows, streams, or timers allocated while Shot is idle.
final class ShotCoordinator {
    private let controller: ShotController
    private var selectionSession: ShotSelectionOverlaySession?
    private var recordingPrepSession: ShotRecordingPrepSession?
    private var recordingHUDSession: ShotRecordingHUDSession?
    private var scrollHUDSession: ShotScrollHUDSession?
    private var quickAccessPanel: ShotQuickAccessPanel?
    private var pinnedWindows: [UUID: ShotPinnedWindow] = [:]
    private var syncedPinnedRevisions: [UUID: Int] = [:]
    private var editorWindow: ShotEditorWindow?
    private var trimWindow: ShotTrimWindow?
    private var toastWindow: ShotToastWindow?
    private var observationTasks: [Task<Void, Never>] = []

    init(controller: ShotController) {
        self.controller = controller

        controller.onPresentSelectionOverlay = { [weak self] snapshots, intent in
            self?.presentSelectionOverlay(snapshots: snapshots, intent: intent)
        }
        controller.onDismissSelectionOverlay = { [weak self] in
            self?.dismissSelectionOverlay()
        }
        controller.onPresentRecordingPrep = { [weak self] snapshots in
            self?.presentRecordingPrep(snapshots: snapshots)
        }
        controller.onDismissRecordingPrep = { [weak self] in
            self?.dismissRecordingPrep()
        }
        controller.onWillStartRecording = { [weak self] target, options in
            self?.presentRecordingHUD(target: target, options: options)
        }
        controller.onRecordingHUDWindowNumbers = { [weak self] in
            self?.recordingHUDSession?.windowNumbers() ?? (excluded: [], included: [])
        }
        controller.onWillStartScrollCapture = { [weak self] target in
            self?.presentScrollHUD(target: target)
        }
        controller.onScrollHUDWindowNumbers = { [weak self] in
            self?.scrollHUDSession?.windowNumbers() ?? []
        }

        observationTasks.append(Task { [weak self] in
            for await count in Observations({ controller.quickAccessItems.count }) {
                guard let self else { break }
                self.syncQuickAccess(itemCount: count)
            }
        })

        observationTasks.append(Task { [weak self] in
            for await state in Observations({ controller.pinnedDocuments.map { ($0.id, $0.revision) } }) {
                guard let self else { break }
                self.syncPinnedWindows(activeStates: state)
            }
        })

        observationTasks.append(Task { [weak self] in
            for await docID in Observations({ controller.editingDocument?.id }) {
                guard let self else { break }
                self.syncEditorWindow(editingID: docID)
            }
        })

        observationTasks.append(Task { [weak self] in
            for await trimID in Observations({ controller.trimmingDocument?.id }) {
                guard let self else { break }
                self.syncTrimWindow(trimmingID: trimID)
            }
        })

        observationTasks.append(Task { [weak self] in
            for await pair in Observations({ (controller.recordingState, controller.activeRecordingTarget != nil) }) {
                guard let self else { break }
                self.syncRecordingHUD(state: pair.0, hasTarget: pair.1)
            }
        })

        observationTasks.append(Task { [weak self] in
            for await pair in Observations({ (controller.scrollState, controller.activeScrollTarget != nil) }) {
                guard let self else { break }
                self.syncScrollHUD(state: pair.0, hasTarget: pair.1)
            }
        })

        observationTasks.append(Task { [weak self] in
            var lastToastID: UUID?
            for await toast in Observations({ controller.activeToast }) {
                guard let self else { break }
                guard toast?.id != lastToastID else { continue }
                lastToastID = toast?.id
                self.syncToastWindow(toast: toast)
            }
        })
    }

    isolated deinit {
        for task in observationTasks {
            task.cancel()
        }
        controller.onPresentSelectionOverlay = nil
        controller.onDismissSelectionOverlay = nil
        controller.onPresentRecordingPrep = nil
        controller.onDismissRecordingPrep = nil
        controller.onWillStartRecording = nil
        controller.onRecordingHUDWindowNumbers = nil
        controller.onWillStartScrollCapture = nil
        controller.onScrollHUDWindowNumbers = nil
        dismissSelectionOverlay()
        dismissRecordingPrep()
        tearDownRecordingHUD()
        tearDownScrollHUD()
        tearDown(quickAccessPanel)
        quickAccessPanel = nil
        for window in pinnedWindows.values {
            window.tearDown()
            tearDown(window)
        }
        pinnedWindows.removeAll()
        syncedPinnedRevisions.removeAll()
        tearDownEditorWindow()
        tearDownTrimWindow()
        tearDown(toastWindow)
        toastWindow = nil
    }

    private func presentSelectionOverlay(snapshots: [ShotDisplaySnapshot], intent: ShotCaptureIntent) {
        dismissSelectionOverlay()
        selectionSession = ShotSelectionOverlaySession(
            snapshots: snapshots,
            intent: intent,
            controller: controller
        )
    }

    private func dismissSelectionOverlay() {
        selectionSession?.tearDown()
        selectionSession = nil
    }

    private func presentRecordingPrep(snapshots: [ShotDisplaySnapshot]) {
        dismissRecordingPrep()
        recordingPrepSession = ShotRecordingPrepSession(
            snapshots: snapshots,
            controller: controller
        )
    }

    private func dismissRecordingPrep() {
        recordingPrepSession?.tearDown()
        recordingPrepSession = nil
    }

    private func presentRecordingHUD(target: ShotRecordingTarget, options: ShotRecordingOptions) {
        tearDownRecordingHUD()
        recordingHUDSession = ShotRecordingHUDSession(
            target: target,
            options: options,
            controller: controller
        )
    }

    private func syncRecordingHUD(state: ShotRecordingState, hasTarget: Bool) {
        switch state {
        case .finalizing:
            recordingHUDSession?.enterFinalizingState()
        case .idle, .preparing:
            if !hasTarget {
                tearDownRecordingHUD()
            }
        case .recording, .paused:
            break
        }
    }

    private func tearDownRecordingHUD() {
        recordingHUDSession?.tearDown()
        recordingHUDSession = nil
    }

    private func presentScrollHUD(target: ShotScrollTarget) {
        tearDownScrollHUD()
        scrollHUDSession = ShotScrollHUDSession(target: target, controller: controller)
    }

    private func syncScrollHUD(state: ShotScrollState, hasTarget: Bool) {
        switch state {
        case .finalizing:
            scrollHUDSession?.enterFinalizingState()
        case .idle, .selecting:
            if !hasTarget {
                tearDownScrollHUD()
            }
        case .capturing:
            break
        }
    }

    private func tearDownScrollHUD() {
        scrollHUDSession?.tearDown()
        scrollHUDSession = nil
    }

    private func tearDown(_ window: NSWindow?) {
        guard let window else { return }
        window.orderOut(nil)
        window.contentView = nil
    }

    private func syncQuickAccess(itemCount: Int) {
        guard itemCount > 0 else {
            tearDown(quickAccessPanel)
            quickAccessPanel = nil
            return
        }

        if let panel = quickAccessPanel {
            panel.updateLayout(itemCount: itemCount)
            panel.orderFrontRegardless()
        } else {
            let panel = ShotQuickAccessPanel(controller: controller)
            quickAccessPanel = panel
            panel.orderFrontRegardless()
        }
    }

    private func syncPinnedWindows(activeStates: [(UUID, Int)]) {
        let activeSet = Set(activeStates.map(\.0))
        for (id, window) in pinnedWindows where !activeSet.contains(id) {
            window.tearDown()
            tearDown(window)
            pinnedWindows.removeValue(forKey: id)
            syncedPinnedRevisions.removeValue(forKey: id)
        }

        for doc in controller.pinnedDocuments {
            let currentRevision = doc.revision
            if let existing = pinnedWindows[doc.id] {
                if syncedPinnedRevisions[doc.id] != currentRevision {
                    syncedPinnedRevisions[doc.id] = currentRevision
                    existing.refreshImage()
                }
            } else {
                let window = ShotPinnedWindow(document: doc, controller: controller)
                pinnedWindows[doc.id] = window
                syncedPinnedRevisions[doc.id] = currentRevision
                window.orderFrontRegardless()
            }
        }
    }

    private func tearDownEditorWindow() {
        guard let window = editorWindow else { return }
        editorWindow = nil
        window.deactivateLiveText()
        tearDown(window)
    }

    private func tearDownTrimWindow() {
        guard let window = trimWindow else { return }
        trimWindow = nil
        window.tearDown()
        tearDown(window)
    }

    private func syncEditorWindow(editingID: UUID?) {
        guard let editingID, let doc = controller.editingDocument, doc.id == editingID else {
            tearDownEditorWindow()
            return
        }

        if let existing = editorWindow, existing.document.id == doc.id {
            existing.show()
            return
        }

        tearDownEditorWindow()
        let window = ShotEditorWindow(document: doc, controller: controller)
        editorWindow = window
        window.show()
    }

    private func syncTrimWindow(trimmingID: UUID?) {
        guard let trimmingID, let doc = controller.trimmingDocument, doc.id == trimmingID else {
            tearDownTrimWindow()
            return
        }

        if let existing = trimWindow, existing.document.id == doc.id {
            existing.show()
            return
        }

        tearDownTrimWindow()
        let window = ShotTrimWindow(document: doc, controller: controller)
        trimWindow = window
        window.show()
    }

    private func syncToastWindow(toast: ShotToastMessage?) {
        tearDown(toastWindow)
        toastWindow = nil

        guard let toast else { return }
        let window = ShotToastWindow(message: toast)
        toastWindow = window
        window.orderFrontRegardless()
    }
}
