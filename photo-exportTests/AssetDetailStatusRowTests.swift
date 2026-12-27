import SwiftUI
import Testing

@testable import Photo_Export

struct AssetDetailStatusRowTests {
  private func record(
    _ status: ExportStatus, error: String? = nil, reason: ExportVariantReason? = nil
  ) -> ExportVariantRecord {
    .init(filename: "FILE.JPG", status: status, exportDate: nil, lastError: error, reason: reason)
  }

  @Test func ownedLibraryVersionsKeepOrderStatusCopyAndTones() {
    let asset = TestAssetFactory.makeAsset(hasAdjustments: true, isLivePhoto: true)
    let variants: [ExportVariant: ExportVariantRecord] = [
      .original: record(.done), .originalPairedVideo: record(.pending),
      .edited: record(.failed, error: "Disk full"), .editedPairedVideo: record(.inProgress),
    ]
    for kind: ExportPlacement.Kind in [.timeline, .favorites, .album] {
      let rows = AssetDetailStatusRow.rows(
        asset: asset, kind: kind, variants: variants,
        settings: .init(selection: .editedWithOriginals, livePhotosPaired: true))
      #expect(
        rows.map(\.text) == [
          "Original: Exported", "Live Photo video: Pending", "Edited failed: Disk full",
          "Edited Live Photo video: Pending",
        ])
      #expect(rows.map(\.color) == [.primary, .primary, .red, .primary])
    }
    #expect(
      AssetDetailStatusRow.rows(asset: asset, kind: .sharedAlbum, variants: variants)
        == [.init(text: "Shared copy: Exported", color: .primary)])
  }

  @Test func savedFileWithoutItsLocationSaysSo() {
    var saved = record(.done)
    saved.location = .missing
    #expect(
      AssetDetailStatusRow.rows(
        asset: TestAssetFactory.makeAsset(), kind: .timeline, variants: [.original: saved])
        == [.init(text: "Original: Exported · Location couldn’t be added", color: .primary)])
    saved.location = .embedded
    #expect(
      AssetDetailStatusRow.rows(
        asset: TestAssetFactory.makeAsset(), kind: .timeline, variants: [.original: saved])
        == [.init(text: "Original: Exported", color: .primary)])
  }

  @Test func fileWithAnAddedLocationIsNotTheOriginalOfAnEdit() {
    var located = record(.done)
    located.location = .embedded
    let asset = TestAssetFactory.makeAsset(hasAdjustments: true)
    let variants: [ExportVariant: ExportVariantRecord] = [
      .original: located, .edited: record(.done),
    ]
    func check(
      _ selection: ExportVersionSelection, _ state: AssetExportStatus.State, original: String
    ) {
      let settings = ExportSettingsSnapshot(selection: selection)
      #expect(
        AssetExportStatus(asset: asset, kind: .timeline, variants: variants, settings: settings)
          .state == state)
      #expect(
        AssetDetailStatusRow.rows(
          asset: asset, kind: .timeline, variants: variants, settings: settings
        ).map(\.text) == [original, "Edited: Exported"])
    }
    check(.editedWithOriginals, .partial, original: "Original: Not exported")
    check(.edited, .complete, original: "Original: Exported")
  }

  @Test func recordedVersionsRemainVisibleWhenPhotosReportsNoEditOrLivePhoto() {
    let asset = TestAssetFactory.makeAsset()
    #expect(
      AssetDetailStatusRow.rows(asset: asset, kind: .album, variants: [.edited: record(.done)])
        == [
          .init(text: "Original: Not exported", color: .secondary),
          .init(text: "Edited: Exported", color: .primary),
        ])
    let rows = AssetDetailStatusRow.rows(
      asset: asset, kind: .timeline,
      variants: [
        .originalPairedVideo: record(.pending), .edited: record(.done),
        .editedPairedVideo: record(.failed),
      ])
    #expect(
      rows.map(\.text) == [
        "Original: Not exported", "Edited: Exported",
      ])
    #expect(rows.last?.color == .primary)
    #expect(AssetDetailStatusRow.rows(asset: asset, kind: .album, variants: [:]).isEmpty)
  }

  @Test func typedRecoveryRowsKeepLiteralCopyAndSecondaryTone() {
    let rows = AssetDetailStatusRow.rows(
      asset: TestAssetFactory.makeAsset(hasAdjustments: true, isLivePhoto: true), kind: .album,
      variants: [
        .original: record(.done),
        .originalPairedVideo: record(.failed, reason: .pairedVideoUnavailable),
        .edited: record(.failed, reason: .editedUnavailableOriginalBackedUp),
      ], settings: .init(selection: .editedWithOriginals, livePhotosPaired: true))
    #expect(
      rows.map(\.text) == [
        "Original: Exported",
        "Live Photo video: Photos doesn't currently expose a paired video for this Live Photo. The still was exported.",
        "Edited version was unavailable. The original was saved as a `_orig` companion.",
        "Edited Live Photo video: Not exported",
      ])
    #expect(rows.map(\.color) == [.primary, .secondary, .secondary, .secondary])
  }

  @Test func exportedDateAppendsTheExistingDateLabel() throws {
    var variant = record(.done)
    variant.exportDate = Date(timeIntervalSince1970: 1_700_000_000)
    let row = try #require(
      AssetDetailStatusRow.rows(
        asset: TestAssetFactory.makeAsset(), kind: .timeline, variants: [.original: variant]
      ).first)
    #expect(row.text.hasPrefix("Original: Exported "))
    #expect(row.text.count > "Original: Exported ".count)
    #expect(row.color == .primary)
  }

  @Test func noRecordStillShowsRequiredFileAndInterruptedHistoryIsNotActive() {
    let asset = TestAssetFactory.makeAsset(hasAdjustments: true)
    let empty = AssetDetailStatusRow.rows(asset: asset, kind: .album, variants: [:])
    #expect(empty.map(\.text) == ["Edited: Not exported"])
    let stale = AssetDetailStatusRow.rows(
      asset: asset, kind: .timeline,
      variants: [
        .edited: record(.inProgress), .original: record(.failed, error: "Optional original"),
      ])
    #expect(stale.map(\.text) == ["Edited: Pending"])
  }

  @Test func savedFormatsAndSerialTransfersUseFactsRatherThanCurrentPreferences() {
    let source = TestAssetFactory.makeAsset(
      hasAdjustments: true, originalUTI: "public.heic", isLivePhoto: true)
    let converted = ExportSettingsSnapshot(
      selection: .editedWithOriginals, livePhotosPaired: true, convertHEICToJPEG: true)
    var edited = record(.done)
    edited.filename = "original_edit.HEIC"
    let existing = AssetDetailStatusRow.rows(
      asset: source, kind: .album, variants: [.edited: edited], settings: converted)
    #expect(existing.contains { $0.text == "Edited: Exported" })
    edited.filename = "original_edit.JPEG"
    let jpeg = AssetDetailStatusRow.rows(
      asset: TestAssetFactory.makeAsset(originalUTI: "public.heic"),
      kind: .album, variants: [.edited: edited])
    #expect(jpeg.contains { $0.text == "JPEG: Exported" })
    let variants: [ExportVariant: ExportVariantRecord] = [
      .original: record(.failed),
      .originalPairedVideo: record(.failed, reason: .pairedVideoUnavailable),
      .edited: record(.inProgress),
    ]
    let status = AssetExportStatus(
      asset: source, kind: .album, variants: variants, settings: converted,
      activity: .init(active: [.original, .edited, .editedPairedVideo], writing: .edited))
    let rows = AssetDetailStatusRow.rows(
      asset: source, kind: .album, variants: variants, settings: converted, status: status)
    #expect(rows.filter { $0.text.contains("Exporting") }.map(\.text) == ["Edited: Exporting"])
    #expect(rows.first?.text.hasPrefix("Original failed") == true)
    #expect(!rows.contains { $0.text.contains("still was exported") })
  }
}
