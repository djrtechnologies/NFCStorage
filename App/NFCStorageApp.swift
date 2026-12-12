import SwiftUI

@main
struct NFCStorageApp: App {
    @StateObject private var model = StorageModel()
    var body: some Scene { WindowGroup { StorageHome().environmentObject(model) } }
}
