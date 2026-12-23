import Foundation
import PorterCore
import Testing
@testable import PorterApp

@MainActor
struct UploadConfirmationTests {
    @Test func confirmationUsesCapturedRequestAfterPresentationDismisses() {
        let model = AppModel()
        let request = AppModel.PendingOverwrite(urls: [], destination: UploadDestination(
            host: SSHHost(name: "original-example"), remotePath: "/target", configPath: nil
        ), names: ["item"])
        model.pendingOverwrite = request
        // SwiftUI can dismiss the alert before invoking its captured action.
        model.pendingOverwrite = nil
        model.confirmOverwrite(request, transferHistory: TransferHistoryStore())
        #expect(model.log == "没有可上传的本地文件。")
        #expect(!model.isUploading)
    }

    @Test func cancellingConfirmationClearsWaitingState() {
        let model = AppModel()
        model.log = "检测到同名项目，等待确认。"
        model.cancelOverwrite()
        #expect(model.pendingOverwrite == nil)
        #expect(model.log == "已取消上传，未覆盖远端项目。")
        #expect(!model.isUploading)
    }
}
