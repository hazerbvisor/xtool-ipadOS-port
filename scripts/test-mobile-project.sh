#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_WORK="$(mktemp -d)"
trap 'rm -rf "$TEST_WORK"' EXIT
cd "$ROOT"
"${XTOOL_HOST_SWIFTC:-swiftc}" -swift-version 6 -o "$TEST_WORK/project-checks" \
  Sources/XToolMobileCore/MobileBuildBackend.swift \
  Sources/XToolMobileCore/MobileProject.swift \
  Sources/XToolMobileCore/PreparedToolchain.swift \
  Sources/XToolMobileCore/MobileManagedRuntime.swift \
  Sources/XToolMobileCore/RuntimeArchive.swift \
  Sources/XToolMobileCore/MobileSwiftSDKConfiguration.swift \
  Sources/XToolMobileCore/MobileProjectSDKSelection.swift \
  Sources/XToolMobileCore/MobileSwiftPMPreparation.swift \
  Sources/XToolMobileCore/MobileLibraryCompatibility.swift \
  Sources/XToolMobileCore/MobileHostArtifactBundle.swift \
  Sources/XToolMobileCore/MobileBinaryFrameworkResolver.swift \
  Sources/XToolMobileCore/MobileAppProject.swift \
  Sources/XToolMobileCore/MobileProjectSettings.swift \
  Sources/XToolMobileCore/MobileProjectIcon.swift \
  Tests/MobileProjectTests/TargetSettingsChecks.swift \
  Sources/XToolMobileCore/MobileXcodeProject.swift \
  Sources/XToolMobileCore/MobileAppStarter.swift \
  Sources/XToolMobileCore/MobileAppExtensionBuilder.swift \
  Sources/XToolMobileCore/MobileProjectBuilder.swift \
  Sources/XToolMobileCore/MobileBuildLogRecovery.swift \
  Sources/XToolMobileCore/MobileConnectionSettings.swift \
  Sources/XToolMobileCore/MobileModuleCache.swift \
  Sources/XToolMobileCore/MobileSwiftJobCache.swift \
  Sources/XToolMobileCore/MobileWorkspaceTools.swift \
  Sources/XToolMobileCore/MobileWorkspaceImport.swift \
  Sources/XToolMobileCore/MobileWorkspacePreferences.swift \
  Sources/XToolMobileCore/MobileGitHubSnapshot.swift \
  Sources/XToolMobileCore/MobileGitReview.swift \
  Tests/MobileProjectTests/WorkspaceImportChecks.swift \
  Tests/MobileProjectTests/RustudioKitImportChecks.swift \
  Sources/XToolMobileCore/MobileIPAPackager.swift \
  Tests/MobileProjectTests/XcodeImportChecks.swift \
  Tests/MobileProjectTests/SDKSelectionChecks.swift \
  Tests/MobileProjectTests/HostAndSwiftPMChecks.swift \
  Sources/XToolMobileCore/MobileBuildCheck.swift \
  Sources/XToolMobileCore/MobileBuildDoctor.swift \
  Sources/XToolMobileCore/MobileNativeArtifact.swift \
  Sources/XToolMobileCore/MobileSDKFrameworkProbe.swift \
  Tests/MobileProjectTests/SDKFrameworkProbeChecks.swift \
  Tests/MobileProjectTests/BuildDiscoveryChecks.swift \
  Tests/MobileProjectTests/NativeArtifactChecks.swift \
  Tests/MobileProjectTests/BuildPipelineAuditChecks.swift \
  Tests/MobileProjectTests/BuildRoadmapChecks.swift \
  Tests/MobileProjectTests/ProjectPipelineChecks.swift
"$TEST_WORK/project-checks"
python3 -m unittest discover -s Tests/MobileProjectTests -p 'test_*.py'
