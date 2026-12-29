import Foundation
import MatronJournal
import MatronModels
import MatronStorage
import MatronViewModels

/// Where replies that haven't been sent are kept: the staged files, the
/// saved reply boxes (`UnsentReplyStore`), the voice notes waiting for
/// Retry, and the attachments queued to send when there is a connection
/// (`MediaOutboxFiles`). In Application Support, not tmp, which the system
/// may empty while the app isn't running. Sign-out wipes all four.
enum UnsentStorage {
    static var root: URL {
        #if os(macOS)
        StoragePaths.appSupport
        #else
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #endif
    }

    static var replies: URL { root.appendingPathComponent("unsent-replies", isDirectory: true) }
    static var stagedAttachments: URL { root.appendingPathComponent("staged-attachments", isDirectory: true) }
    static var failedVoiceNotes: URL { root.appendingPathComponent("failed-voice-notes", isDirectory: true) }
    static var queuedMedia: URL { root.appendingPathComponent("queued-media", isDirectory: true) }

    /// Points staging at Application Support, makes the store, and clears
    /// staged files nothing refers to. Called once, from `AppDependencies.init`.
    @MainActor static func makeStore() -> UnsentReplyStore {
        StagedAttachment.useStagingDirectory(stagedAttachments)
        MediaOutboxFiles.use(queuedMedia)
        let store = UnsentReplyStore(directory: replies)
        store.sweepOrphans()
        return store
    }

    /// Deletes the voice notes kept for Retry, and the attachments queued
    /// to send. Sign-out, on every path: the session's own `reset()` only
    /// runs where the shell is on screen.
    static func removeFailedVoiceNotes() {
        MediaOutboxFiles.removeAll()
        let fm = FileManager.default
        for file in (try? fm.contentsOfDirectory(at: failedVoiceNotes, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: file)
        }
    }

    /// The app's one voice-note session, keeping failed notes for Retry
    /// across launches once signed in (`restoreSavedFailures`). Cheap: it
    /// reads nothing until then.
    @MainActor static func makeVoiceNoteSession() -> VoiceNoteSession {
        VoiceNoteSession(recorder: VoiceRecorder(), failedNotesDirectory: failedVoiceNotes)
    }
}

@MainActor
extension AppDependencies {
    /// How `VoiceNoteSession` sends a failed note again after a relaunch,
    /// when the closure that started it is gone: to the reply box showing
    /// its item or conversation now, or to one made for the purpose. A
    /// note that fails again goes back into that place's saved reply.
    ///
    /// A note saved to go alone (voice mode's) goes through `noteAlone`
    /// instead, so a draft left in that place's reply box stays there.
    /// The Mac has no voice mode and passes none; a note-alone row there
    /// falls back to the reply box rather than losing its Retry.
    func voiceNoteDeliverer(for session: UserSession,
                            noteAlone: ((VoiceNoteSession.Target) -> VoiceNoteSession.Deliver)? = nil)
        -> (VoiceNoteSession.Target, VoiceNoteSession.Delivery) -> VoiceNoteSession.Deliver? {
        { [weak self] target, delivery in
            guard let self else { return nil }
            if delivery == .noteAlone, let noteAlone { return noteAlone(target) }
            switch target.kind {
            case .item(let itemID):
                let vm = (self.unsentReplies.box(for: .item(itemID)) as? ItemDetailViewModel)
                    ?? self.makeItemDetailViewModel(for: session, itemID: itemID, isStandIn: true)
                return { url, _ in await vm.sendVoiceNote(url: url) }
            case .conversation(let roomID):
                let composer = (self.unsentReplies.box(for: .conversation(roomID)) as? ComposerViewModel)
                    ?? ComposerViewModel(roomID: roomID, timeline: self.timelineService(for: session, roomID: roomID),
                                         commands: [], unsentReplies: self.unsentReplies,
                                         // Sends the note alone; a failure goes back to
                                         // the chat's saved message or the composer on screen.
                                         isStandIn: true)
                return { url, duration in await composer.sendVoiceNote(url: url, duration: duration) }
            }
        }
    }
}
