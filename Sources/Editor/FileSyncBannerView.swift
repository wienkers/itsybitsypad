import AppKit
import Bonsplit
import SwiftUI

struct FileSyncBannerView: View {
    let issue: TabFileIssue
    let isDark: Bool
    let onCompare: () -> Void
    let onKeepLocal: () -> Void
    let onUseDisk: () -> Void
    let onRevealBackups: () -> Void
    let onRecreate: () -> Void
    let onRetrySave: () -> Void
    let onSaveAs: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: iconName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            Text(titleText)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.88))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(helpText)

            Spacer(minLength: 4)

            actionButtons
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.08))
                .frame(height: 0.5)
        }
    }

    private var iconName: String {
        switch issue {
        case .conflict:
            return "arrow.triangle.branch"
        case .missingOnDisk:
            return "exclamationmark.triangle"
        case .saveFailed:
            return "externaldrive.badge.exclamationmark"
        }
    }

    private var titleText: String {
        switch issue {
        case .conflict(let conflict):
            let hasBackup = conflict.archiveReceipt != nil
            if conflict.isICloudConflict {
                return hasBackup
                    ? String(localized: "banner.conflict.icloud_title", defaultValue: "iCloud conflict – backup saved")
                    : String(localized: "banner.conflict.icloud_paused", defaultValue: "iCloud conflict – autosave paused")
            }
            return hasBackup
                ? String(localized: "banner.conflict.title", defaultValue: "Changed on disk – backup saved")
                : String(localized: "banner.conflict.paused", defaultValue: "Changed on disk – autosave paused")
        case .missingOnDisk:
            return String(
                localized: "banner.missing_file.title",
                defaultValue: "File moved or deleted on disk"
            )
        case .saveFailed:
            return String(
                localized: "banner.save_failed.title",
                defaultValue: "Could not save to disk"
            )
        }
    }

    private var helpText: String {
        switch issue {
        case .conflict(let conflict):
            if conflict.archiveReceipt != nil {
                return String(
                    localized: "banner.conflict.backup_hint",
                    defaultValue: "Autosave is paused for this file and backup copies of both versions were saved automatically."
                )
            }
            return String(
                localized: "banner.conflict.paused_hint",
                defaultValue: "Autosave is paused for this file so neither version is overwritten."
            )
        case .missingOnDisk(let url):
            return url.path
        case .saveFailed(let message):
            return message
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch issue {
        case .conflict(let conflict):
            HStack(spacing: 5) {
                if !conflict.isNonUTF8 {
                    bannerButton(
                        String(localized: "banner.conflict.compare", defaultValue: "Compare"),
                        action: onCompare
                    )
                }
                bannerButton(
                    String(localized: "banner.conflict.keep_local", defaultValue: "Keep mine"),
                    prominent: true,
                    action: onKeepLocal
                )
                if !conflict.isNonUTF8 {
                    bannerButton(
                        String(localized: "banner.conflict.use_disk", defaultValue: "Use disk"),
                        action: onUseDisk
                    )
                } else {
                    bannerButton(
                        String(localized: "banner.missing_file.save_as", defaultValue: "Save as…"),
                        action: onSaveAs
                    )
                }
                if conflict.archiveReceipt != nil {
                    Button(action: onRevealBackups) {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                            .frame(width: 22, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "banner.conflict.show_backups", defaultValue: "Show backups in Finder"))
                }
            }

        case .missingOnDisk:
            HStack(spacing: 5) {
                bannerButton(
                    String(localized: "banner.missing_file.recreate", defaultValue: "Recreate"),
                    prominent: true,
                    action: onRecreate
                )
                bannerButton(
                    String(localized: "banner.missing_file.save_as", defaultValue: "Save as…"),
                    action: onSaveAs
                )
            }

        case .saveFailed:
            HStack(spacing: 5) {
                bannerButton(
                    String(localized: "banner.save_failed.retry", defaultValue: "Retry"),
                    prominent: true,
                    action: onRetrySave
                )
                bannerButton(
                    String(localized: "banner.missing_file.save_as", defaultValue: "Save as…"),
                    action: onSaveAs
                )
            }
        }
    }

    private func bannerButton(_ title: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: prominent ? .semibold : .regular))
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(
                    Capsule()
                        .fill(prominent
                            ? Color.primary.opacity(isDark ? 0.18 : 0.12)
                            : Color.primary.opacity(isDark ? 0.09 : 0.06))
                )
        }
        .buttonStyle(.plain)
    }
}
