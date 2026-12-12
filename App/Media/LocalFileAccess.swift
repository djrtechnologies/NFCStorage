import Foundation

nonisolated final class LocalFileAccess: @unchecked Sendable {
    let url: URL
    private let scoped: Bool
    init(url: URL) throws {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        self.url = url; scoped = url.startAccessingSecurityScopedResource()
    }
    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
    func prepare() async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            var coordinationError: NSError?
            var readingError: Error?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
                do { let handle = try FileHandle(forReadingFrom: readable); try handle.close() }
                catch { readingError = error }
            }
            if let coordinationError { throw coordinationError }
            if let readingError { throw readingError }
        }.value
        try Task.checkCancellation()
    }
}
