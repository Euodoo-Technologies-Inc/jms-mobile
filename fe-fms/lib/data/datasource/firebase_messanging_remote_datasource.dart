import 'dart:convert';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:get/get.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fms/core/constants/variables.dart';
import 'package:fms/core/navigation/navigation_controller.dart';
import 'package:fms/data/datasource/auth_remote_datasource.dart';
import 'package:fms/page/jobs/controller/jobs_controller.dart';
import 'package:fms/page/jobs/presentation/job_details_page.dart';

/// Top-level function required by Firebase for background isolate invocation.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  await Firebase.initializeApp();
  final ds = FirebaseMessangingRemoteDatasource();
  await ds.ensureLocalNotificationsReady();
  await ds.showNotification(
    title: message.notification?.title,
    body: message.notification?.body,
    jobId: message.data['job_id'],
    type: message.data['type'],
  );
}

/// Datasource for handling Firebase Cloud Messaging (Push Notifications).
class FirebaseMessangingRemoteDatasource {
  // Singleton so background handler reuses the same instance.
  static final _instance = FirebaseMessangingRemoteDatasource._internal();
  factory FirebaseMessangingRemoteDatasource() => _instance;
  FirebaseMessangingRemoteDatasource._internal();

  static const _channelId = 'efms_job_notifications';
  static const _channelName = 'Job Notifications';
  static const _channelDesc = 'Notifications for new and updated jobs';

  final _firebaseMessaging = FirebaseMessaging.instance;
  final _localNotifications = FlutterLocalNotificationsPlugin();
  bool _initialized = false;
  bool _localReady = false;

  /// Lightweight init for background handler (no permissions, no listeners).
  Future<void> ensureLocalNotificationsReady() async {
    if (_localReady) return;
    _localReady = true;

    const androidSettings = AndroidInitializationSettings('@mipmap/ic_notif');
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    const initSettings = InitializationSettings(
      android: androidSettings,
      iOS: iosSettings,
    );
    await _localNotifications.initialize(initSettings);

    // Create notification channel (required on Android 8+).
    final androidPlugin =
        _localNotifications.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    await androidPlugin?.createNotificationChannel(
      const AndroidNotificationChannel(
        _channelId,
        _channelName,
        description: _channelDesc,
        importance: Importance.high,
        playSound: true,
        enableVibration: true,
      ),
    );
  }

  /// Full init — called after login or session restore.
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    // 1–2. Ask for notification permission (permission_handler, then FCM).
    // The four-wheels session asks too when it starts (#55), and Android
    // refuses a second ask while one is on screen. That one's answer covers
    // this app either way, and everything below (token, handlers, taps)
    // must still be set up, so a refused ask is not a reason to stop.
    try {
      await Permission.notification.request();
      await _firebaseMessaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );
    } catch (e) {
      debugPrint('Notification permission ask skipped: $e');
    }

    // 3. Ensure local notifications plugin and channel are ready.
    await ensureLocalNotificationsReady();

    // 4. Re-initialize with tap callback.
    const androidSettings = AndroidInitializationSettings('@mipmap/ic_notif');
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
    );
    const initSettings = InitializationSettings(
      android: androidSettings,
      iOS: iosSettings,
    );
    await _localNotifications.initialize(
      initSettings,
      onDidReceiveNotificationResponse: _onNotificationTapped,
    );

    // 5. Get FCM token and send to backend.
    final token = await _firebaseMessaging.getToken();
    if (kDebugMode) {
      debugPrint('FCM Token: $token');
    }
    if (token != null) {
      await _sendTokenToBackend(token);
    }

    // 6. Listen to token refresh.
    _firebaseMessaging.onTokenRefresh.listen(_sendTokenToBackend);

    // 7. Handle cold-start tap (app was killed, user tapped notification).
    final initial = await FirebaseMessaging.instance.getInitialMessage();
    if (initial != null) {
      _handleNotificationNavigation(
        jobId: initial.data['job_id'],
        type: initial.data['type'],
      );
    }

    // 8. Foreground messages — show local notification + refresh jobs.
    FirebaseMessaging.onMessage.listen((msg) {
      final notification = msg.notification;
      if (notification == null) return;
      showNotification(
        title: notification.title,
        body: notification.body,
        jobId: msg.data['job_id'],
        type: msg.data['type'],
      );
      if (Get.isRegistered<JobsController>()) {
        Get.find<JobsController>().refresh();
      }
    });

    // 9. Background tap — user tapped notification while app was in background.
    FirebaseMessaging.onMessageOpenedApp.listen((msg) {
      _handleNotificationNavigation(
        jobId: msg.data['job_id'],
        type: msg.data['type'],
      );
    });
  }

  /// Shows a local notification with job_id and type encoded in the payload.
  Future<void> showNotification({
    String? title,
    String? body,
    String? jobId,
    String? type,
  }) async {
    final id = int.tryParse(jobId ?? '') ??
        (DateTime.now().millisecondsSinceEpoch ~/ 1000);

    // Encode job_id and type as JSON payload so the tap handler can use them.
    final payload = jsonEncode({'job_id': jobId ?? '', 'type': type ?? ''});

    await _localNotifications.show(
      id,
      title,
      body,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          _channelName,
          channelDescription: _channelDesc,
          importance: Importance.high,
          priority: Priority.high,
          playSound: true,
          icon: '@mipmap/ic_notif',
          enableVibration: true,
        ),
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: true,
          presentSound: true,
        ),
      ),
      payload: payload,
    );
  }

  /// Notification types that should navigate to job details.
  static const _jobNotificationTypes = {
    'new_job',
    'job_assigned',
    'job_reassigned',
    'reschedule_approved',
    'reschedule_rejected',
  };

  /// Navigate to job details if a valid job_id is provided, otherwise just
  /// switch to the Jobs tab and refresh.
  Future<void> _handleNotificationNavigation({
    String? jobId,
    String? type,
  }) async {
    // Refresh job lists first — a just-assigned job is only in the lists
    // once this lands, so the search below must wait for it.
    if (Get.isRegistered<JobsController>()) {
      try {
        await Get.find<JobsController>().refresh();
      } catch (_) {
        // Offline / failed refresh: search whatever is already loaded.
      }
    }

    final parsedId = int.tryParse(jobId ?? '');
    final hasValidJobId = parsedId != null && parsedId > 0;
    final isJobType = type == null || _jobNotificationTypes.contains(type);

    if (hasValidJobId && isJobType) {
      _navigateToJobDetails(parsedId);
    } else {
      // Fallback: just switch to Jobs tab.
      _switchToJobsTab();
    }
  }

  /// Switch the bottom nav to the Jobs tab.
  void _switchToJobsTab() {
    if (Get.isRegistered<NavigationController>()) {
      final nav = Get.find<NavigationController>();
      final idx = nav.titles.indexOf('Jobs');
      if (idx >= 0) nav.changeTab(idx);
    }
  }

  /// Find the job in the already-loaded lists and navigate to JobDetailsPage.
  /// If the job isn't found locally, switch to Jobs tab as a fallback.
  void _navigateToJobDetails(int jobId) {
    if (!Get.isRegistered<JobsController>()) {
      _switchToJobsTab();
      return;
    }

    final controller = Get.find<JobsController>();

    // Search ongoing jobs first (most relevant for drivers).
    final ongoingData = controller.ongoingJobsResponse.value?.data;
    if (ongoingData != null) {
      for (final job in ongoingData) {
        if (job.jobId == jobId) {
          Get.to(() => JobDetailsPage(job: job, isOngoing: true));
          return;
        }
      }
    }

    // Search all available jobs.
    final allData = controller.allJobsResponse.value?.data;
    if (allData != null) {
      for (final job in allData) {
        if (job.jobId == jobId) {
          Get.to(() => JobDetailsPage(job: job));
          return;
        }
      }
    }

    // Job not found in local data — switch to Jobs tab (the refresh above
    // will load the latest data so the user can find it).
    _switchToJobsTab();
  }

  void _onNotificationTapped(NotificationResponse response) {
    String? jobId;
    String? type;
    if (response.payload != null && response.payload!.isNotEmpty) {
      try {
        final data = jsonDecode(response.payload!) as Map<String, dynamic>;
        jobId = data['job_id']?.toString();
        type = data['type']?.toString();
      } catch (_) {}
    }
    _handleNotificationNavigation(jobId: jobId, type: type);
  }

  Future<void> _sendTokenToBackend(String token) async {
    final prefs = await SharedPreferences.getInstance();
    final lastToken = prefs.getString(Variables.prefFcmToken);
    if (lastToken == token) return; // Skip if already sent.

    final apiKey = prefs.getString(Variables.prefApiKey);
    if (apiKey == null || apiKey.isEmpty) return;

    try {
      await AuthRemoteDataSource().updateFcmToken(token);
      await prefs.setString(Variables.prefFcmToken, token);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Failed to update FCM token: $e');
      }
    }
  }

  /// Resets state so FCM can be re-initialized on next login.
  void reset() {
    _initialized = false;
    _localReady = false;
  }
}
