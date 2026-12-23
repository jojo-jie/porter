import Foundation
import Testing
@testable import PorterApp

struct RemoteEditSyncRevisionTests {
    @Test func saveDuringUploadRemainsDirtyUntilFollowUpCompletes() {
        let original = Date(timeIntervalSince1970: 100)
        let firstSave = Date(timeIntervalSince1970: 200)
        let secondSave = Date(timeIntervalSince1970: 300)
        var revision = RemoteEditSyncRevision(syncedModificationDate: original)

        #expect(revision.needsUpload(modificationDate: firstSave))
        // The first transfer began before the editor saved a second time.
        revision.didUpload(modificationDateAtStart: firstSave)
        #expect(revision.needsUpload(modificationDate: secondSave))
        revision.didUpload(modificationDateAtStart: secondSave)
        #expect(!revision.needsUpload(modificationDate: secondSave))
    }

    @Test func restoredOlderModificationDateIsStillAChange() {
        let revision = RemoteEditSyncRevision(syncedModificationDate: Date(timeIntervalSince1970: 200))
        #expect(revision.needsUpload(modificationDate: Date(timeIntervalSince1970: 100)))
    }

    @Test func missingFileDoesNotRequestUpload() {
        let revision = RemoteEditSyncRevision(syncedModificationDate: Date(timeIntervalSince1970: 200))
        #expect(!revision.needsUpload(modificationDate: nil))
    }

    @Test func unknownRevisionDoesNotAcknowledgeLaterSave() {
        var revision = RemoteEditSyncRevision(syncedModificationDate: Date(timeIntervalSince1970: 100))
        revision.didUpload(modificationDateAtStart: nil)
        #expect(revision.needsUpload(modificationDate: Date(timeIntervalSince1970: 200)))
    }
}
