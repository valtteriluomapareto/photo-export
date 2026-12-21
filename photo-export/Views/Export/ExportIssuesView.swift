import SwiftUI

/// Failed variants from current export records, with matching Auto Export retry history.
struct ExportIssuesView: View {
  @Environment(ExportManager.self) private var manager: ExportManager?
  @Environment(PhotoLibraryManager.self) private var photoLibraryManager
  @EnvironmentObject private var autoSyncManager: AutoSyncManager
  @State private var loadedMetadata:
    (request: ExportIssueMetadataRequest, values: [String: ExportIssue.AssetMetadata])?
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif
  @EnvironmentObject private var exportDestinationManager: ExportDestinationManager
  @Environment(ExportRecordStore.self) private var exportRecordStore
  @Environment(CollectionExportRecordStore.self) private var collectionExportRecordStore

  private var snapshot: ExportIssuesProjection.Snapshot {
    ExportIssuesProjection.snapshot(
      destinationId: exportDestinationManager.destinationId,
      timeline: exportRecordStore, collections: collectionExportRecordStore,
      retryState: autoSyncManager.currentRetryState,
      retryDestinationId: autoSyncManager.currentRetryDestinationId)
  }

  private var metadataRequest: ExportIssueMetadataRequest {
    ExportIssueMetadataRequest(
      destinationId: exportDestinationManager.destinationId,
      libraryRevision: photoLibraryManager.libraryRevision, rows: snapshot.rows)
  }

  var body: some View {
    let raw = snapshot
    let request = ExportIssueMetadataRequest(
      destinationId: exportDestinationManager.destinationId,
      libraryRevision: photoLibraryManager.libraryRevision, rows: raw.rows)
    let metadata = loadedMetadata?.request == request ? loadedMetadata?.values ?? [:] : [:]
    let current = ExportIssuesProjection.Snapshot(
      rows: raw.rows.map { $0.enriched(with: metadata[$0.assetId]) },
      unavailableStores: raw.unavailableStores)
    VStack(spacing: 0) {
      if let feedback = manager?.retryFeedback(for: exportDestinationManager.destinationId) {
        Text(feedback.rawValue).font(.callout).padding(10).accessibilityIdentifier("retry-feedback")
      }
      if !current.unavailableStores.isEmpty {
        Text(
          exportDestinationManager.destinationId == nil
            ? "Choose an export destination to view its issues."
            : "\(current.unavailableStores.joined(separator: " and ")) records are unavailable or unsaved. This list may be incomplete."
        )
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding()
      }
      if current.rows.isEmpty {
        if current.unavailableStores.isEmpty {
          emptyState
        } else {
          Spacer()
          Text("Export issue information is unavailable.").foregroundStyle(.secondary)
          Spacer()
        }
      } else {
        issuesList(
          current.rows,
          canRetry: exportDestinationManager.canExportNow)
      }
    }
    .frame(minWidth: 460, minHeight: 460)
    .task(id: request) {
      guard let values = await request.load(using: photoLibraryManager),
        !Task.isCancelled, request == metadataRequest
      else { return }
      loadedMetadata = (request, values)
      #if DEBUG
        bodyCounter?.record(
          "issue-metadata:\(request.destinationId ?? "none"):\(request.libraryRevision)")
      #endif
    }
  }

  private var emptyState: some View {
    VStack(spacing: 12) {
      Image(systemName: "checkmark.seal").font(.system(size: 48)).foregroundStyle(.secondary)
      Text("No Export Issues").font(.headline)
      Text("No failed versions are recorded for the current destination.")
        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .padding(40)
  }

  private func issuesList(_ rows: [ExportIssue], canRetry: Bool) -> some View {
    let grouped = Dictionary(grouping: rows, by: \.category)
    return Form {
      ForEach(AutoSyncFailureCategory.allCases, id: \.self) { category in
        if let entries = grouped[category] {
          Section(header: Self.header(for: category, count: entries.count)) {
            ForEach(entries) { entry in
              ExportIssueRow(
                availability: autoSyncManager.retryAvailability(for: entry.scopeKey),
                exportDestinationManager: exportDestinationManager,
                entry: entry, canRetry: canRetry)
            }
          }
        }
      }
    }
    .formStyle(.grouped)
  }

  private static func header(for category: AutoSyncFailureCategory, count: Int) -> some View {
    HStack(spacing: 6) {
      Image(systemName: Self.icon(for: category))
        .foregroundStyle(Self.tint(for: category))
      Text(Self.title(for: category))
      Text("(\(count))")
        .foregroundStyle(.secondary)
    }
  }

  private static func icon(for category: AutoSyncFailureCategory) -> String {
    switch category {
    case .destinationUnavailable, .destinationPermission, .destinationNoSpace,
      .destinationCollision:
      return "externaldrive.badge.exclamationmark"
    case .assetMissing, .resourceMissing:
      return "photo.badge.exclamationmark"
    case .photoKitTransient:
      return "photo.stack"
    case .iCloudTransient:
      return "icloud.slash"
    case .unknown:
      return "questionmark.circle"
    }
  }

  private static func tint(for category: AutoSyncFailureCategory) -> Color {
    switch category {
    case .destinationUnavailable, .iCloudTransient, .photoKitTransient: return .orange
    case .destinationPermission, .destinationNoSpace, .destinationCollision, .assetMissing,
      .resourceMissing:
      return .red
    case .unknown: return .secondary
    }
  }

  private static func title(for category: AutoSyncFailureCategory) -> String {
    switch category {
    case .destinationUnavailable: return "Destination Unavailable"
    case .destinationPermission: return "Destination Permission"
    case .destinationNoSpace: return "Destination Out of Space"
    case .destinationCollision: return "Destination File Conflict"
    case .assetMissing: return "Asset Missing"
    case .resourceMissing: return "Resource Unavailable"
    case .photoKitTransient: return "Photos Library Transient"
    case .iCloudTransient: return "iCloud / Network"
    case .unknown: return "Other"
    }
  }

}

struct ExportIssueRow: View {
  let availability: AutoSyncManager.RetryAvailability
  let exportDestinationManager: ExportDestinationManager
  @Environment(ExportRecordStore.self) private var exportRecordStore
  @Environment(CollectionExportRecordStore.self) private var collectionExportRecordStore
  @Environment(ExportManager.self) private var manager: ExportManager?
  @Environment(\.locale) private var locale
  let entry: ExportIssue
  let canRetry: Bool

  var body: some View {
    let target = manager.flatMap { RetryTarget(entry, manager: $0) }
    let primaryLine = entry.primaryLine(locale: locale)
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(primaryLine).font(.callout).foregroundStyle(.secondary)
        Spacer()
        if let attempts = entry.retry?.attemptCount, attempts > 1 {
          Text("\(attempts) attempts").font(.caption).foregroundStyle(.secondary)
        }
      }
      Text(entry.scopeLabel).font(.callout).foregroundStyle(.secondary)
      Text(entry.assetId).font(.caption.monospaced()).foregroundStyle(.tertiary)
        .textSelection(.enabled)
      if entry.variant == nil {
        Text("Version key: \(entry.id.variantRaw)").font(.caption.monospaced())
          .foregroundStyle(.secondary).textSelection(.enabled)
      }
      Text(
        ExportVariantRecovery.friendlyCopy(for: entry.reason, label: entry.variantLabel)
          ?? entry.message
      )
      .font(.callout).fixedSize(horizontal: false, vertical: true)
      HStack {
        Text(timeFooter).font(.caption).foregroundStyle(.tertiary)
        Spacer()
        if entry.showsRetry, let manager {
          Button("Retry") {
            if let target { manager.retryFailures([target]) }
          }
          .controlSize(.small)
          .disabled(
            !canRetry || manager.hasActiveExportWork || manager.activeRunContext != nil
              || target?.isCurrent() != true
          )
          .help(
            target?.unavailableReason ?? "Retry only this file with the current export settings.")
        }
      }
      if !entry.isCovered && !entry.showsRetry {
        Text("This version can’t be retried here.").font(.caption).foregroundStyle(.secondary)
      } else if entry.showsRetry && !canRetry {
        Text(exportDestinationManager.exportUnavailableHelp).font(.caption).foregroundStyle(
          .secondary)
      } else if entry.showsRetry
        && (manager?.hasActiveExportWork == true || manager?.activeRunContext != nil)
      {
        Text("Wait for the export queue to finish before retrying.").font(.caption).foregroundStyle(
          .secondary)
      } else if let reason = target?.unavailableReason {
        Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(
          horizontal: false, vertical: true)
      } else if entry.showsRetry && target?.isCurrent() != true {
        Text("Check your backup folder, then export the month or collection again.").font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 2)
  }

  private var timeFooter: String {
    entry.timeFooter(availability: availability, now: Date())
  }
}

extension ExportIssue {
  /// The row's footer: when it last failed, then what happens next for its retry.
  func timeFooter(availability: AutoSyncManager.RetryAvailability, now: Date) -> String {
    guard let date = failedAt else { return "Failure time unavailable" }
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .short
    let result = "Last failed \(formatter.localizedString(for: date, relativeTo: now))"
    guard !isCovered, let retry else { return result }
    if availability == .off { return result + " · Auto Export is off" }
    guard retry.nextEligibleAt != nil || retry.category == .destinationUnavailable else {
      return result + " · needs action"
    }
    switch availability {
    case .excluded: return result + " · Outside your Auto Export selection"
    case .held: return result + " · Waiting for a Photos change or Export Now"
    case .selected, .off: break
    }
    guard let next = retry.nextEligibleAt else {
      return result + " · eligible when the destination returns"
    }
    return result
      + (next > now
        ? " · eligible for automatic retry after \(next.formatted(date: .abbreviated, time: .standard))"
        : " · eligible to retry now")
  }
}
