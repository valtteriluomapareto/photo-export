//
//  ContentView.swift
//  photo-export
//
//  Created by Valtteri Luoma on 22.4.2025.
//

import AppKit
import Foundation
import Photos
import SwiftUI

/// Top-level router for the app's three states: pre-onboarding, onboarding, and the
/// authorized library view. `LibraryRootView` owns the authorized split-view layout
/// so this view can keep routing separate from library presentation.
struct ContentView: View {
  /// Set once first-run setup is done; until then the main window shows onboarding.
  nonisolated static let onboardingCompletedDefaultsKey = "hasCompletedOnboarding"

  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif
  @Environment(PhotoLibraryManager.self) private var photoLibraryManager
  @Environment(\.screenshotSurfaceKey) private var screenshotSurfaceKey
  /// Action-only references for onboarding auto-skip in `onAppear`, with no body subscriptions.
  /// History readiness arrives separately as a render-time value from the app owner.
  let destinationManager: ExportDestinationManager
  let recordStore: ExportRecordStore
  /// Render-time readiness supplied by the observing app owner, independently of the action-only refs.
  let timelineHistoryState: RecordStoreState

  // Onboarding — default to false for new users; existing users are auto-detected in .onAppear
  #if DEBUG
    @Environment(\.controlLibrarySurface) private var initialLibrarySurface
  #else
    private let initialLibrarySurface: ScreenshotSurfaceResolver.Surface? = nil
  #endif

  @AppStorage(ContentView.onboardingCompletedDefaultsKey) private var hasCompletedOnboarding: Bool =
    false

  // Debug-only: launch with `--force-onboarding` to route straight to `OnboardingView`,
  // regardless of Photos authorization or saved onboarding state. Lets you preview and
  // iterate on the first-run screens without disturbing real app state — handy because a
  // Debug build is rarely Photos-authorized, so the router would otherwise land on
  // `AuthorizationView`. Always false in release builds.
  private static let forceOnboarding: Bool = {
    #if DEBUG
      return CommandLine.arguments.contains("--force-onboarding")
    #else
      return false
    #endif
  }()

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("content-root")
    #endif
    Group {
      if Self.forceOnboarding || (photoLibraryManager.isAuthorized && !hasCompletedOnboarding) {
        OnboardingView(historyState: timelineHistoryState) {
          hasCompletedOnboarding = true
        }
      } else if photoLibraryManager.isAuthorized {
        LibraryRootView(
          screenshotSurfaceKey: screenshotSurfaceKey, timelineHistoryState: timelineHistoryState,
          initialSurface: initialLibrarySurface)
      } else {
        AuthorizationView(photoLibraryManager: photoLibraryManager)
      }
    }
    .onAppear {
      // Auto-skip onboarding for existing users who already have an export destination
      // or records.
      if !hasCompletedOnboarding {
        let hasDestination = destinationManager.selectedFolderURL != nil
        let hasRecords = !recordStore.recordsById.isEmpty
        if hasDestination || hasRecords {
          hasCompletedOnboarding = true
        }
      }
    }
  }
}

extension ContentView: Equatable {
  /// Compares the injected references by identity, for `.equatable()` at the call site.
  /// The `@AppStorage` property otherwise makes SwiftUI re-run this body every time
  /// `App.body` rebuilds the view. Its preferences and tracked environment reads still
  /// invalidate the body. History-readiness value changes also reach the active child.
  nonisolated static func == (lhs: ContentView, rhs: ContentView) -> Bool {
    lhs.destinationManager === rhs.destinationManager && lhs.recordStore === rhs.recordStore
      && lhs.timelineHistoryState == rhs.timelineHistoryState
  }
}

struct AuthorizationView: View {
  @Environment(\.openURL) private var openURL
  let photoLibraryManager: PhotoLibraryManager

  var body: some View {
    VStack(spacing: 20) {
      Image(systemName: "photo.on.rectangle.angled")
        .resizable()
        .scaledToFit()
        .frame(width: 100, height: 100)
        .foregroundColor(.blue)

      Text("Photo Library Access Required")
        .font(.title)
        .bold()

      Text(
        "This app needs access to your Photos library to back up photos and videos to external storage."
      )
      .multilineTextAlignment(.center)
      .padding(.horizontal)

      if photoLibraryManager.authorizationStatus == .denied
        || photoLibraryManager.authorizationStatus == .restricted
      {
        let message = PhotosAccessGuidance.message
        Text(message)
          .foregroundColor(.secondary)
          .padding()

        Button("Open System Settings", action: openSystemSettings)
          .padding()
      } else {
        ProgressView()
          .padding()
        Text("Waiting for Photos access…")
          .foregroundColor(.secondary)
      }
    }
    .padding()
    .firstRunWindowMinSize()
    // `PhotoLibraryManager.observeAppActivation` refreshes access on every activation.
    .task {
      photoLibraryManager.refreshAuthorizationStatus()
      if photoLibraryManager.authorizationStatus == .notDetermined {
        _ = await photoLibraryManager.requestAuthorization()
      }
    }
  }

  private func openSystemSettings() {
    openURL(
      URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!)
  }
}

struct YearRow: View {
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif
  @Environment(ExportManager.self) private var exportManager
  @Environment(PhotoLibraryManager.self) private var library

  let year: Int
  let totalAssets: Int
  let totalCountsByMonth: [Int: Int]
  let adjustedCountsByMonth: [Int: Int?]
  let source: Int?

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("timeline-year-body:\(year)")
    #endif
    let current =
      source == library.libraryRevision
      && totalCountsByMonth.allSatisfy {
        $0.value == 0 || (adjustedCountsByMonth[$0.key] ?? nil) != nil
      }
    let months = Dictionary(
      uniqueKeysWithValues: (1...12).map { ($0, current ? totalCountsByMonth[$0] ?? 0 : 0) })
    let group = CoverageGroup.timeline(
      year: year, counts: months, total: totalAssets,
      store: exportManager.exportRecordStore, library: library,
      unavailable: source == library.libraryRevision
        && (!current || months.values.reduce(0, +) != totalAssets))
    HStack(spacing: 8) {
      Text(verbatim: String(year))
      Spacer()
      CoverageBadge(group, title: String(year), manager: exportManager, isYear: true)
    }
    .contentShape(Rectangle())
    .accessibilityIdentifier("timeline-year:\(year)")
  }
}

struct MonthRow: View {
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif
  @Environment(ExportManager.self) private var exportManager
  @Environment(PhotoLibraryManager.self) private var library

  let year: Int
  let month: Int
  let total: Int
  let adjusted: Int?
  let source: Int?

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("timeline-month-body:\(year)-\(month)")
    #endif
    let current = source == library.libraryRevision && adjusted != nil
    let group = CoverageGroup.timeline(
      year: year, counts: [month: current ? total : 0], total: total,
      store: exportManager.exportRecordStore, library: library,
      unavailable: source == library.libraryRevision && !current)
    HStack(spacing: 8) {
      Text(MonthFormatting.name(for: month))
      Spacer()
      CoverageBadge(
        group, title: "\(MonthFormatting.name(for: month)) \(year)", manager: exportManager)
    }
    .contentShape(Rectangle())
    .accessibilityIdentifier("timeline-month:\(year)-\(month)")
  }
}
