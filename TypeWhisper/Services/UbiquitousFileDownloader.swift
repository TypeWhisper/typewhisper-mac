import Foundation

/// Brings a file that iCloud Drive keeps only in the cloud onto this Mac before
/// it is read. With "Optimize Mac Storage", iCloud Drive replaces older files in
/// Desktop and Documents with placeholders that hold no data; reading their audio
/// fails ("Operation Stopped") until the file is downloaded again.
struct UbiquitousFileDownloader: Sendable {
    enum Status: Equatable, Sendable {
        /// Not in iCloud Drive, or downloaded.
        case local
        /// In iCloud Drive and not on this Mac.
        case notDownloaded
        /// In iCloud Drive; its last download failed with this reason.
        case failed(String)
    }

    enum DownloadError: LocalizedError, Equatable {
        case timedOut(fileName: String)
        case failed(fileName: String, reason: String)

        var errorDescription: String? {
            switch self {
            case .timedOut(let name):
                localizedAppText(
                    "“\(name)” is in iCloud Drive and did not finish downloading. Check your internet connection and iCloud Drive, then try again.",
                    de: "„\(name)“ liegt in iCloud Drive und wurde nicht fertig geladen. Prüfe die Internetverbindung und iCloud Drive und versuche es erneut.",
                    ja: "「\(name)」はiCloud Driveにあり、ダウンロードが完了しませんでした。インターネット接続とiCloud Driveを確認して、もう一度お試しください。",
                    zh: "“\(name)”位于 iCloud 云盘中，未能下载完成。请检查网络连接和 iCloud 云盘，然后重试。",
                    es: "«\(name)» está en iCloud Drive y no terminó de descargarse. Comprueba la conexión a internet e iCloud Drive y vuelve a intentarlo.",
                    ru: "«\(name)» находится в iCloud Drive и не загрузился до конца. Проверьте подключение к интернету и iCloud Drive и повторите попытку."
                )
            case .failed(let name, let reason):
                localizedAppText(
                    "“\(name)” could not be downloaded from iCloud Drive: \(reason)",
                    de: "„\(name)“ konnte nicht aus iCloud Drive geladen werden: \(reason)",
                    ja: "「\(name)」をiCloud Driveからダウンロードできませんでした: \(reason)",
                    zh: "无法从 iCloud 云盘下载“\(name)”：\(reason)",
                    es: "No se pudo descargar «\(name)» de iCloud Drive: \(reason)",
                    ru: "Не удалось загрузить «\(name)» из iCloud Drive: \(reason)"
                )
            }
        }
    }

    let status: @Sendable (URL) -> Status
    let startDownload: @Sendable (URL) throws -> Void
    let sleep: @Sendable (Duration) async throws -> Void
    /// How long a download may take in all; a long meeting can be hundreds of megabytes.
    var timeout: Duration = .seconds(600)
    var pollInterval: Duration = .milliseconds(500)

    static let live = UbiquitousFileDownloader(
        status: liveStatus(of:),
        startDownload: { try FileManager.default.startDownloadingUbiquitousItem(at: $0) },
        sleep: { try await Task.sleep(for: $0) }
    )

    static func liveStatus(of url: URL) -> Status {
        // A URL caches its resource values, so each check reads them afresh.
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemDownloadingErrorKey,
        ]), values.isUbiquitousItem == true else {
            return .local
        }
        switch values.ubiquitousItemDownloadingStatus {
        case .current?, .downloaded?, nil:
            return .local
        default:
            if let error = values.ubiquitousItemDownloadingError {
                return .failed(error.localizedDescription)
            }
            return .notDownloaded
        }
    }

    /// Whether the file's data is on this Mac, without downloading it.
    func isLocal(_ url: URL) -> Bool {
        status(url) == .local
    }

    /// Returns once the file is on this Mac, downloading it from iCloud Drive
    /// first when needed. Throws `DownloadError` when the download fails or
    /// takes longer than `timeout`, and `CancellationError` when cancelled.
    func ensureLocal(_ url: URL) async throws {
        guard status(url) != .local else { return }
        let name = url.lastPathComponent
        do {
            try startDownload(url)
        } catch {
            throw DownloadError.failed(fileName: name, reason: error.localizedDescription)
        }
        try await waitUntilLocal(url)
    }

    /// Waits like `ensureLocal` for a download that runs already, without starting one.
    func waitUntilLocal(_ url: URL) async throws {
        let name = url.lastPathComponent
        var waited: Duration = .zero
        while true {
            try Task.checkCancellation()
            if waited >= timeout {
                throw DownloadError.timedOut(fileName: name)
            }
            try await sleep(pollInterval)
            waited += pollInterval
            // An error from an earlier attempt can still show right after the
            // start, so the status is read only after the first wait.
            switch status(url) {
            case .local:
                return
            case .failed(let reason):
                throw DownloadError.failed(fileName: name, reason: reason)
            case .notDownloaded:
                continue
            }
        }
    }
}
