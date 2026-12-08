import 'dart:async';
import 'package:flutter/foundation.dart';
import 'dart:developer';

import 'package:get/get.dart';
import 'package:fms/core/widgets/app_feedback.dart';
import 'package:fms/core/network/api_client.dart';
import 'package:fms/core/services/connectivity_service.dart';
import 'package:fms/core/services/image_storage_service.dart';
import 'package:fms/data/datasource/cancel_job_datasource.dart';
import 'package:fms/data/datasource/finish_job_datasource.dart';
import 'package:fms/data/datasource/reschedule_job_datasource.dart';
import 'package:fms/data/models/offline_queue_item.dart';
import 'package:fms/data/repository/offline_queue_repository.dart';
import 'package:fms/page/jobs/controller/jobs_controller.dart';

class SyncService extends GetxService {
  final OfflineQueueRepository _queueRepo = OfflineQueueRepository();
  final FinishJobDatasource _finishDatasource = FinishJobDatasource();
  final CancelJobDatasource _cancelDatasource = CancelJobDatasource();
  final RescheduleJobDatasource _rescheduleDatasource = RescheduleJobDatasource();

  bool _isSyncing = false;

  Future<SyncService> init() async {
    // Reset any stale 'syncing' items back to 'pending' (app-kill recovery)
    await _queueRepo.resetSyncingToPending();

    // Listen to connectivity changes
    final connectivity = Get.find<ConnectivityService>();
    ever(connectivity.isConnected, (bool connected) {
      if (connected) {
        // Wait for connection to stabilize before syncing
        Future.delayed(const Duration(seconds: 3), () {
          if (connectivity.isConnected.value) {
            syncAll();
          }
        });
      }
    });

    return this;
  }

  Future<void> syncAll() async {
    if (_isSyncing) return;
    _isSyncing = true;

    // Skip company type validation during sync to reduce failure points
    ApiClient.skipValidation = true;

    try {
      final items = await _queueRepo.getPendingItems();
      if (items.isEmpty) return;

      log('Syncing ${items.length} queued action(s)...', name: 'SyncService');
      AppFeedback.info('Syncing ${items.length} queued action(s)...');

      final connectivity = Get.find<ConnectivityService>();

      final results = {for (final o in _SyncOutcome.values) o: <int?>[]};
      for (final item in items) {
        // Check connectivity before each item
        if (!connectivity.isConnected.value) {
          log('Lost connectivity mid-sync, stopping.', name: 'SyncService');
          break;
        }

        final outcome = await _syncItem(item);
        if (outcome != null) results[outcome]!.add(item.jobId);
      }

      // One notice for the run: the banner holds one at a time, so per-job
      // notices replaced each other and a discarded job could go unseen.
      final summary = syncSummary(
        synced: results[_SyncOutcome.synced]!,
        discarded: results[_SyncOutcome.discarded]!,
        retrying: results[_SyncOutcome.retrying]!,
      );
      if (summary != null) {
        if (summary.isError) {
          AppFeedback.error(summary.message);
        } else if (results[_SyncOutcome.retrying]!.isNotEmpty) {
          AppFeedback.info(summary.message);
        } else {
          AppFeedback.success(summary.message);
        }
      }

      // Refresh jobs controller if registered
      try {
        if (Get.isRegistered<JobsController>()) {
          Get.find<JobsController>().refresh();
        }
      } catch (_) {}
    } catch (e) {
      log('Sync error: $e', name: 'SyncService', level: 1000);
    } finally {
      ApiClient.skipValidation = false;
      _isSyncing = false;
    }
  }

  Future<_SyncOutcome?> _syncItem(OfflineQueueItem item) async {
    final itemId = item.id;
    if (itemId == null) return null;

    try {
      await _queueRepo.markSyncing(itemId);

      switch (item.actionType) {
        case OfflineActionType.finish:
          await _syncFinish(item);
        case OfflineActionType.cancel:
          await _syncCancel(item);
        case OfflineActionType.reschedule:
          await _syncReschedule(item);
      }

      // Success: clean up
      await _queueRepo.delete(itemId);
      if (item.imagePaths != null && item.imagePaths!.isNotEmpty) {
        await ImageStorageService.deleteImages(item.imagePaths!);
      }

      log('Job #${item.jobId} synced successfully', name: 'SyncService');
      return _SyncOutcome.synced;
    } catch (e) {
      log('Failed to sync job #${item.jobId}: $e', name: 'SyncService', level: 1000);

      final newRetryCount = item.retryCount + 1;
      if (newRetryCount >= 3) {
        // Max retries exhausted — discard
        await _queueRepo.delete(itemId);
        if (item.imagePaths != null && item.imagePaths!.isNotEmpty) {
          await ImageStorageService.deleteImages(item.imagePaths!);
        }

        return _SyncOutcome.discarded;
      } else {
        // Reset to pending for retry on next sync cycle
        await _queueRepo.resetToPendingWithRetry(itemId, newRetryCount);

        return _SyncOutcome.retrying;
      }
    }
  }

  Future<void> _syncFinish(OfflineQueueItem item) async {
    List<String> imagesBase64 = [];
    if (item.imagePaths != null && item.imagePaths!.isNotEmpty) {
      imagesBase64 = await ImageStorageService.loadImagesAsBase64(item.imagePaths!);
    }

    final response = await _finishDatasource.finishJob(
      jobId: item.jobId,
      imagesBase64: imagesBase64,
      notes: item.payload['notes'] as String?,
    ).timeout(const Duration(seconds: 60));

    if (response.success != true) {
      throw Exception(response.message ?? 'Server rejected finish request');
    }
  }

  Future<void> _syncCancel(OfflineQueueItem item) async {
    final response = await _cancelDatasource.cancelJob(
      jobId: item.jobId,
      reason: item.payload['reason'] as String? ?? '',
    );

    if (response.success != true) {
      throw Exception(response.message ?? 'Server rejected cancel request');
    }
  }

  Future<void> _syncReschedule(OfflineQueueItem item) async {
    final newDateStr = item.payload['new_date'] as String?;
    if (newDateStr == null) {
      throw Exception('Missing reschedule date');
    }

    final response = await _rescheduleDatasource.rescheduleJob(
      jobId: item.jobId,
      newDate: DateTime.parse(newDateStr),
      notes: item.payload['notes'] as String?,
    );

    if (response.success != true) {
      throw Exception(response.message ?? 'Server rejected reschedule request');
    }
  }
}

enum _SyncOutcome { synced, discarded, retrying }

/// The one notice for a sync run, or null when nothing was attempted. A
/// discarded job leads and makes it an error: its finish data and photos
/// are gone, and the driver has to redo the job's report.
@visibleForTesting
({String message, bool isError})? syncSummary({
  required List<int?> synced,
  required List<int?> discarded,
  required List<int?> retrying,
}) {
  String jobs(int n) => n == 1 ? '1 job' : '$n jobs';
  String named(List<int?> ids) =>
      '${ids.length == 1 ? 'Job' : 'Jobs'} ${ids.map((id) => '#$id').join(', ')}';

  if (discarded.isNotEmpty) {
    final others = synced.isEmpty
        ? ''
        : ' ${synced.length} other ${synced.length == 1 ? 'job' : 'jobs'} synced.';
    return (
      message: '${named(discarded)} could not be synced after 3 attempts and '
          '${discarded.length == 1 ? 'was' : 'were'} discarded.$others',
      isError: true,
    );
  }
  if (retrying.isNotEmpty) {
    final done = synced.isEmpty ? '' : '${jobs(synced.length)} synced. ';
    return (
      message: '$done${named(retrying)} will be retried.',
      isError: false,
    );
  }
  if (synced.isEmpty) return null;
  return (
    message: synced.length == 1
        ? 'Job #${synced.single} synced successfully.'
        : '${jobs(synced.length)} synced successfully.',
    isError: false,
  );
}
