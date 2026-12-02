import AppKit
import Observation

/// Bridges `ShotController` state to on-demand Shot windows and panels without leaking UI types into `Shot/`.
/// Keeps zero windows allocated while Shot is idle.
final class ShotCoordinator {
    private let controller: ShotController
    private var selectionSession: ShotSelectionOverlaySession?
    private var quickAccessPanel: ShotQuickAccessPanel?
    private var pinnedWindows: [UUID: ShotPinnedWindow] = [:]
    private var syncedPinnedRevisions: [UUID: Int] = [:]
    private var editorWindow: ShotEditorWindow?
    private var toastWindow: ShotToastWindow?
    private var observationTasks: [Task<Void, Never>] = []

    init(controller: ShotController) {
        self.controller = controller

        controller.onPresentSelectionOverlay = { [weak self] snapshots in
            self?.presentSelectionOverlay(snapshots: snapshots)
        }
        controller.onDismissSelectionOverlay = { [weak self] in
            self?.dismissSelectionOverlay()
        }

        observationTasks.append(Task { [weak self] in
            for await count in Observations({ controller.recentDocuments.count }) {
                self?.syncQuickAccess(documentCount: count)
            }
        })

        observationTasks.append(Task { [weak self] in
            for await state in Observations({ controller.pinnedDocuments.map { ($0.id, $0.revision) } }) {
                self?.syncPinnedWindows(activeStates: state)
            }
        })

        observationTasks.append(Task { [weak self] in
            for await docID in Observations({ controller.editingDocument?.id }) {
                self?.syncEditorWindow(editingID: docID)
            }
        })

        observationTasks.append(Task { [weak self] in
            for await toast in Observations({ controller.activeToast }) {
                self?.syncToastWindow(toast: toast)
            }
        })
    }

    isolated deinit {
        for task in observationTasks {
            task.cancel()
        }
        dismissSelectionOverlay()
        tearDown(quickAccessPanel)
        quickAccessPanel = nil
        for window in pinnedWindows.values {
            window.tearDown()
            tearDown(window)
        }
        pinnedWindows.removeAll()
        syncedPinnedRevisions.removeAll()
        if let editorWindow {
            self.editorWindow = nil
            editorWindow.deactivateLiveText()
            tearDown(editorWindow)
        }
        tearDown(toastWindow)
        toastWindow = nil
    }

    private func presentSelectionOverlay(snapshots: [ShotDisplaySnapshot]) {
        dismissSelectionOverlay()
        selectionSession = ShotSelectionOverlaySession(
            snapshots: snapshots,
            controller: controller
        )
    }

    private func dismissSelectionOverlay() {
        selectionSession?.tearDown()
        selectionSession = nil
    }

    private func tearDown(_ window: NSWindow?) {
        guard let window else { return }
        window.orderOut(nil)
        window.contentView = nil
    }

    private func syncQuickAccess(documentCount: Int) {
        guard documentCount > 0 else {
            tearDown(quickAccessPanel)
            quickAccessPanel = nil
            return
        }

        if let panel = quickAccessPanel {
            panel.updateLayout(documentCount: documentCount)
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

    private func syncEditorWindow(editingID: UUID?) {
        guard let editingID, let doc = controller.editingDocument, doc.id == editingID else {
            if let window = editorWindow {
                editorWindow = nil
                window.deactivateLiveText()
                tearDown(window)
            }
            return
        }

        if let existing = editorWindow, existing.document.id == doc.id {
            existing.show()
            return
        }

        if let previous = editorWindow {
            editorWindow = nil
            previous.deactivateLiveText()
            tearDown(previous)
        }
        let window = ShotEditorWindow(document: doc, controller: controller)
        editorWindow = window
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
