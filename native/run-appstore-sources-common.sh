#!/bin/sh
# Shared source list for host-test runners that compile AppStore.swift
# standalone. AppStore.swift pulls in most of the domain layer, so every such
# runner needs the same dependency closure; keeping it here means a new
# AppStore dependency is added once instead of in every runner.
#
# Sourced (after ROOT_DIR is set) by the run-calendar-editor,
# run-export-import-ui, run-phase9-qualification, run-pricebook-ui,
# run-schedule-booking-settings and run-store-integration runners. Each runner
# appends only its own extras (views, presentation models) and its main.swift.
#
# Phase 12.00b.2-A review M6: the list also carries the host-only in-memory
# Keychain (`HostTestSupport/HostInMemoryKeychain.swift`); every host-test
# `AppStore` is built on `hostTestSecureSettingsStore()` unless it injects a
# fake, so no runner reads or writes the real login Keychain.
#
# Phase 12 (12.00b.2-L): `NativeBookingOwnerResponses.swift` extends AppStore
# (the owner-response outcomes and their notices), so it follows AppStore.swift.
#
# Phase 20 (job forms): AppStore.swift uses `Domain/NativeJobForms.swift` (photo
# capture from a form item), and `NativeJobFormsStore.swift` extends AppStore
# with the forms API, so it follows AppStore.swift too. The review fixes
# (2026-10-03) hold unsaved form text as `NativeJobFormsPresentation.HeldText`,
# so `Domain/NativeJobFormsPresentation.swift` is listed too.
#
# Phase 21 (properties & equipment): `Domain/NativePropertiesEquipment.swift` is
# used by AppStore.swift, the customer merge, record deletion and the Today
# insights; `NativePropertiesEquipmentStore.swift` extends AppStore with the
# properties API, so it follows AppStore.swift.
#
# Phase 34 (referrals): booking intake, merge-free reads, the Today insight and
# the Money card use `Domain/NativeReferrals.swift` and
# `Domain/NativeReferralReport.swift`; `NativeReferralsStore.swift` extends
# AppStore with the referral API, so it follows AppStore.swift.
#
# Phase 24 (autopay): `Domain/NativeAutopay.swift` (pure status policy) and
# `NativeAutopayService.swift` (the owner-route transport) are AppStore
# dependencies.
#
# Phase 33 (campaigns and customer tags): customer merge and CSV import use
# `Domain/NativeCustomerTags.swift`, the Today insights use
# `Domain/NativeServiceHistory.swift`, and `NativeCampaignsStore.swift`
# extends AppStore with the campaigns API over the campaign Domain files.
#
# Phase 26 (calendar sync): AppStore.swift owns the calendar sync coordinator,
# which needs the pure busy/mirror domain, the calendar access seam (its
# EventKit adapter compiles on the host but host tests inject a fake) and the
# Worker transport; `NativeCalendarSyncStore.swift` extends AppStore.
#
# Coach own-key providers and on-device tier (spec 2026-10-16): AppStore runs
# the complexity gate (`Domain/NativeCoachComplexity.swift`). The FoundationModels
# adapter (`NativeOnDeviceCoachModel.swift`) is never listed: host tests inject
# a fake `NativeOnDeviceCoachGenerating`.
#
# Phase 19 (e-signatures): AppStore builds every approval snapshot through
# `NativeESignatureStore.swift` (an AppStore extension, after AppStore.swift),
# which needs the pure `Domain/NativeESignature.swift` and the signed-record
# transport `NativeESignatureTransport.swift`.
APPSTORE_TEST_SOURCES="
$ROOT_DIR/native/HostTestSupport/HostInMemoryKeychain.swift
$ROOT_DIR/native/TradeReadyNative/Domain/FinancialDomain.swift
$ROOT_DIR/native/TradeReadyNative/Domain/BusinessRules.swift
$ROOT_DIR/native/TradeReadyNative/Domain/CanonicalModels.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeQuoteExpiry.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeLeadSourceReport.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeLeadSource.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeReferrals.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeReferralReport.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativePropertiesEquipment.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCustomerTags.swift
$ROOT_DIR/native/TradeReadyNative/Domain/CanonicalSnapshot.swift
$ROOT_DIR/native/TradeReadyNative/Domain/SnapshotRepository.swift
$ROOT_DIR/native/TradeReadyNative/Models.swift
$ROOT_DIR/native/TradeReadyNative/Domain/JobInvoiceDomain.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeInvoiceList.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeInvoiceEditing.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeInvoicePaymentLinks.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeInvoiceNotifications.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeAppRatingPrompt.swift
$ROOT_DIR/native/TradeReadyNative/NativeStripeConnect.swift
$ROOT_DIR/native/TradeReadyNative/Domain/UIModelAdapters.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeQuoteOptions.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeJobForms.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeJobFormsPresentation.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeESignature.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeRecurringJobs.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeRecurringInvoices.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeSchedule.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCalendar.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeAvailability.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCalendarBusy.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCalendarMirror.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeBookingIntake.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeBookingAttention.swift
$ROOT_DIR/native/TradeReadyNative/NativeBookingAdministration.swift
$ROOT_DIR/native/TradeReadyNative/NativeEventKitBridge.swift
$ROOT_DIR/native/TradeReadyNative/NativeCalendarSyncTransport.swift
$ROOT_DIR/native/TradeReadyNative/NativeCalendarSyncCoordinator.swift
$ROOT_DIR/native/TradeReadyNative/NativeBookingResponse.swift
$ROOT_DIR/native/TradeReadyNative/NativePortalAdministration.swift
$ROOT_DIR/native/TradeReadyNative/NativeScheduleBookingStore.swift
$ROOT_DIR/native/TradeReadyNative/LegacyDataImporter.swift
$ROOT_DIR/native/TradeReadyNative/LegacyMigrationCoordinator.swift
$ROOT_DIR/native/TradeReadyNative/NativePasswordRecovery.swift
$ROOT_DIR/native/TradeReadyNative/NativeOnboarding.swift
$ROOT_DIR/native/TradeReadyNative/NativeAuxiliaryStateActivation.swift
$ROOT_DIR/native/TradeReadyNative/NativeCustomerIdentity.swift
$ROOT_DIR/native/TradeReadyNative/NativeCustomerDuplicateDismissals.swift
$ROOT_DIR/native/TradeReadyNative/NativeGlobalSearch.swift
$ROOT_DIR/native/TradeReadyNative/NativeJobList.swift
$ROOT_DIR/native/TradeReadyNative/NativeAuthenticatedIdentity.swift
$ROOT_DIR/native/TradeReadyNative/NativeSupabaseAuth.swift
$ROOT_DIR/native/TradeReadyNative/NativeAppleSignIn.swift
$ROOT_DIR/native/TradeReadyNative/NativeGoogleSignIn.swift
$ROOT_DIR/native/TradeReadyNative/NativeSyncCursor.swift
$ROOT_DIR/native/TradeReadyNative/NativeInitialSync.swift
$ROOT_DIR/native/TradeReadyNative/NativeMutationQueue.swift
$ROOT_DIR/native/TradeReadyNative/NativeRecordDeletion.swift
$ROOT_DIR/native/TradeReadyNative/NativeSyncBackfill.swift
$ROOT_DIR/native/TradeReadyNative/NativeMutationPushClassification.swift
$ROOT_DIR/native/TradeReadyNative/NativeSupabasePush.swift
$ROOT_DIR/native/TradeReadyNative/NativeRejectedChangeStore.swift
$ROOT_DIR/native/TradeReadyNative/NativeSyncCoordinator.swift
$ROOT_DIR/native/TradeReadyNative/NativeBackgroundRefresh.swift
$ROOT_DIR/native/TradeReadyNative/NativeDerivedStatePublisher.swift
$ROOT_DIR/native/TradeReadyNative/NativeJobPhotoTransfer.swift
$ROOT_DIR/native/TradeReadyNative/NativeJobPhotoImport.swift
$ROOT_DIR/native/TradeReadyNative/NativeEstimateApprovalLink.swift
$ROOT_DIR/native/TradeReadyNative/NativeChangeOrderApprovalLink.swift
$ROOT_DIR/native/TradeReadyNative/NativeESignatureTransport.swift
$ROOT_DIR/native/TradeReadyNative/NativeJobProfitability.swift
$ROOT_DIR/native/TradeReadyNative/NativeTimeTracking.swift
$ROOT_DIR/native/TradeReadyNative/NativeReviewRequests.swift
$ROOT_DIR/native/TradeReadyNative/NativeReviewRequestStore.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeSetupChecklist.swift
$ROOT_DIR/native/TradeReadyNative/NativeSetupChecklistStore.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeInsightMutes.swift
$ROOT_DIR/native/TradeReadyNative/NativeInsightMuteStore.swift
$ROOT_DIR/native/TradeReadyNative/NativeInvoiceDelivery.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeAutopay.swift
$ROOT_DIR/native/TradeReadyNative/NativeAutopayService.swift
$ROOT_DIR/native/TradeReadyNative/NativeInvoicePDF.swift
$ROOT_DIR/native/TradeReadyNative/NativeEstimateDelivery.swift
$ROOT_DIR/native/TradeReadyNative/NativeEstimateFollowUp.swift
$ROOT_DIR/native/TradeReadyNative/NativeEstimateFollowUpNotifications.swift
$ROOT_DIR/native/TradeReadyNative/NativeRemotePush.swift
$ROOT_DIR/native/TradeReadyNative/NativeNotificationCategories.swift
$ROOT_DIR/native/TradeReadyNative/NativeAppointmentNotifications.swift
$ROOT_DIR/native/TradeReadyNative/NativeChangeOrders.swift
$ROOT_DIR/native/TradeReadyNative/NativeSubscription.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCashBasis.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeMoneyReports.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeMoneyReportsJobs.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeMoneyReportsReadModels.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeMoneyCardModels.swift
$ROOT_DIR/native/TradeReadyNative/NativeTaxBreakdown.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCSVExport.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeZipArchive.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCSVImport.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeImportMapping.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeImportEngine.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeMileage.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeExpenseComposer.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeReceiptMedia.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeLogoMedia.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativePricebook.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeTaxSettings.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeBusinessSnapshot.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCoachPrompt.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCoachQuickPrompts.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeChatMarkdown.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCoachTranscript.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCoachComplexity.swift
$ROOT_DIR/native/TradeReadyNative/NativeCoachTransport.swift
$ROOT_DIR/native/TradeReadyNative/NativeReceiptOCR.swift
$ROOT_DIR/native/TradeReadyNative/NativePricebookAI.swift
$ROOT_DIR/native/TradeReadyNative/NativeAITransport.swift
$ROOT_DIR/native/TradeReadyNative/NativeAIConsent.swift
$ROOT_DIR/native/TradeReadyNative/NativeAIProvider.swift
$ROOT_DIR/native/TradeReadyNative/NativeAIProviderKeyPolicy.swift
$ROOT_DIR/native/TradeReadyNative/NativeAIProviderKeyStore.swift
$ROOT_DIR/native/TradeReadyNative/NativeAIProviderKeyOwnerTag.swift
$ROOT_DIR/native/TradeReadyNative/NativeAccountBoundaryStepRecord.swift
$ROOT_DIR/native/TradeReadyNative/NativeImportHistory.swift
$ROOT_DIR/native/TradeReadyNative/NativeAccountDeletion.swift
$ROOT_DIR/native/TradeReadyNative/NativeTypedAccountState.swift
$ROOT_DIR/native/TradeReadyNative/NativeDeepLinkParser.swift
$ROOT_DIR/native/TradeReadyNative/Widgets/Shared/WidgetAppGroup.swift
$ROOT_DIR/native/TradeReadyNative/Widgets/Shared/WidgetSnapshot.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeWidgetSnapshot.swift
$ROOT_DIR/native/TradeReadyNative/NativeWidgetMirror.swift
$ROOT_DIR/native/TradeReadyNative/NativeAppGroupInbox.swift
$ROOT_DIR/native/TradeReadyNative/Widgets/Shared/WidgetActionFieldRules.swift
$ROOT_DIR/native/TradeReadyNative/NativeWidgetOwnerGate.swift
$ROOT_DIR/native/TradeReadyNative/NativeDeepLinkRouting.swift
$ROOT_DIR/native/TradeReadyNative/NativeRemotePushRouting.swift
$ROOT_DIR/native/TradeReadyNative/NativeWidgetActionReplay.swift
$ROOT_DIR/native/TradeReadyNative/BuildEnvironment.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeServiceHistory.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeTodayInsights.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeAttributionCode.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCampaignMessage.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCampaignDrafting.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCampaignSegments.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeCampaignResults.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeInsightsCardPolicy.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeTodayBriefing.swift
$ROOT_DIR/native/TradeReadyNative/NativeErrorRedaction.swift
$ROOT_DIR/native/TradeReadyNative/NativeCrashReporting.swift
$ROOT_DIR/native/TradeReadyNative/NativeAnalytics.swift
$ROOT_DIR/native/TradeReadyNative/Domain/NativeInvoiceBulk.swift
$ROOT_DIR/native/TradeReadyNative/NativeAnalyticsEvents.swift
$ROOT_DIR/native/TradeReadyNative/NativePerformanceMetrics.swift
$ROOT_DIR/native/TradeReadyNative/NativeSupportDiagnostics.swift
$ROOT_DIR/native/TradeReadyNative/NativeRunMarker.swift
$ROOT_DIR/native/TradeReadyNative/AppStore.swift
$ROOT_DIR/native/TradeReadyNative/NativeBookingOwnerResponses.swift
$ROOT_DIR/native/TradeReadyNative/NativeJobFormsStore.swift
$ROOT_DIR/native/TradeReadyNative/NativeReferralsStore.swift
$ROOT_DIR/native/TradeReadyNative/NativePropertiesEquipmentStore.swift
$ROOT_DIR/native/TradeReadyNative/NativeCampaignsStore.swift
$ROOT_DIR/native/TradeReadyNative/NativeCalendarSyncStore.swift
$ROOT_DIR/native/TradeReadyNative/NativeESignatureStore.swift
"
