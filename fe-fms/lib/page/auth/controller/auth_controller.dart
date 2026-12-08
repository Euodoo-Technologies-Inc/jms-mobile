import 'dart:developer';

import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:fms/core/constants/variables.dart';
import 'package:fms/core/network/api_client.dart';
import 'package:fms/core/services/subscription.dart';
import 'package:fms/core/services/sync_service.dart';
import 'package:fms/core/storage/secure_storage.dart';
import 'package:fms/core/widgets/app_feedback.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:fms/data/datasource/auth_remote_datasource.dart';
import 'package:fms/data/datasource/firebase_messanging_remote_datasource.dart';
import 'package:fms/data/datasource/traxroot_datasource.dart';
import 'package:fms/data/repository/job_cache_repository.dart';
import 'package:fms/page/dispatch/controller/dispatch_auth_controller.dart';
import 'package:fms/data/repository/offline_queue_repository.dart';
import 'package:fms/data/models/traxroot_driver_model.dart';
import 'package:fms/data/models/traxroot_geozone_model.dart';
import 'package:fms/data/models/traxroot_icon_model.dart';
import 'package:fms/data/models/traxroot_object_group_model.dart';
import 'package:fms/data/models/traxroot_object_model.dart';
import 'package:fms/data/models/traxroot_object_status_model.dart';
import 'package:fms/nav_bar.dart';
import 'package:fms/page/auth/presentation/login_chooser_page.dart';
import 'package:fms/page/dispatch/service/dispatch_notice_service.dart';
import 'package:fms/page/home/controller/home_controller.dart';
import 'package:fms/page/jobs/controller/jobs_controller.dart';
import 'package:fms/page/profile/controller/profile_controller.dart';
import 'package:fms/page/vehicles/controller/vehicles_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Controller for handling authentication logic.
///
/// Manages user session, login, logout, and preloading of essential data.
class AuthController extends GetxController {
  final RxBool isLoading = false.obs;
  final RxBool isAuthenticated = false.obs;
  final RxString apiKey = ''.obs;
  final RxnString userRole = RxnString();
  /// User identity, persisted at login and hydrated on cold start so the
  /// profile page renders instantly with no network fetch (mirrors how the
  /// four-wheels surface caches the rider).
  final RxnString fullName = RxnString();
  final RxnString userEmail = RxnString();
  final _storage = SecureStorage();

  @override
  void onInit() {
    super.onInit();
    checkSession();
  }

  /// Checks if the user is currently authenticated.
  ///
  /// Verifies if an API key exists in secure storage. If found, it updates the
  /// authentication state and loads the user's subscription plan.
  Future<void> checkSession() async {
    isLoading.value = true;
    try {
      final token = await _storage.read(Variables.prefApiKey);
      if (token != null && token.isNotEmpty) {
        apiKey.value = token;
        isAuthenticated.value = true;

        // Load CompanyType from SharedPreferences and update subscription service
        final prefs = await SharedPreferences.getInstance();
        final companyType = prefs.getInt(Variables.prefCompanyType);
        if (companyType != null) {
          subscriptionService.currentPlan = companyType == 2
              ? Plan.pro
              : Plan.basic;
        }

        final role = prefs.getString(Variables.prefUserRole);
        userRole.value = role;

        // Hydrate cached identity so Profile renders with no fetch.
        fullName.value = prefs.getString(Variables.prefFullName);
        userEmail.value = prefs.getString(Variables.prefEmail);

        _initializeFcm();

        // Trigger pending sync if any queued items exist
        Future.microtask(() {
          try {
            if (Get.isRegistered<SyncService>()) {
              Get.find<SyncService>().syncAll();
            }
          } catch (_) {}
        });
      } else {
        isAuthenticated.value = false;
      }
    } catch (e) {
      isAuthenticated.value = false;
    } finally {
      isLoading.value = false;
    }
  }

  /// Logs in the user with a token.
  ///
  /// Stores the provided token and updates the authentication state.
  Future<void> login(String token) async {
    await _storage.write(Variables.prefApiKey, token);
    apiKey.value = token;
    isAuthenticated.value = true;
  }

  /// Logs in the user with email and password.
  ///
  /// Authenticates with the remote server, stores user credentials and preferences,
  /// preloads Traxroot data, and navigates to the main application.
  Future<void> loginWithCredentials({
    required String email,
    required String password,
    required BuildContext context,
  }) async {
    final dataSource = AuthRemoteDataSource();

    try {
      // Get FCM token to send with login request
      String? fcmToken;
      try {
        fcmToken = await FirebaseMessaging.instance.getToken();
      } catch (_) {}

      final res = await dataSource.login(
        email: email.trim(),
        password: password,
        firebaseToken: fcmToken,
      );

      final prefs = await SharedPreferences.getInstance();
      final apiKeyResult = res.data?.apiKey;
      final userID = res.data?.userId;
      final company = res.data?.company;
      final companyId = res.data?.companyId;
      final companyType = res.data?.companyType;
      final companyLabel = res.data?.companyLabel;
      final hasTraxroot = res.data?.hasTraxroot ?? false;
      final fullname = res.data?.fullname;
      // Fall back to the typed email if the response omits it.
      final resolvedEmail = (res.data?.email?.isNotEmpty == true)
          ? res.data!.email!
          : email.trim();

      log(
        'HasTraxroot: $hasTraxroot',
        name: 'Login',
        level: 800,
      );

      if (apiKeyResult == null || apiKeyResult.isEmpty) {
        throw Exception("Couldn't log in. Try again.");
      }

      await prefs.setString(Variables.prefApiKey, apiKeyResult);
      await _storage.write(Variables.prefApiKey, apiKeyResult);
      apiKey.value = apiKeyResult;

      log(userID.toString(), name: 'Login', level: 800);

      if (userID != null && userID.toString().isNotEmpty) {
        await prefs.setString(Variables.prefUserID, userID.toString());
      }

      if (company != null) {
        await prefs.setString(Variables.prefCompany, company);
      }

      if (companyId != null) {
        await prefs.setInt(Variables.prefCompanyID, companyId);
      }

      if (companyType != null) {
        await prefs.setInt(Variables.prefCompanyType, companyType);
        subscriptionService.currentPlan = companyType == 2
            ? Plan.pro
            : Plan.basic;
        log(
          'Company type: $companyType, Plan: ${subscriptionService.currentPlan}',
          name: 'Login',
          level: 800,
        );
      }

      if (companyLabel != null) {
        await prefs.setString(Variables.prefCompanyLabel, companyLabel);
      }

      await prefs.setBool(Variables.prefHasTraxroot, hasTraxroot);

      // Persist identity so the profile page never needs to fetch it.
      if (fullname != null && fullname.isNotEmpty) {
        await prefs.setString(Variables.prefFullName, fullname);
      }
      if (resolvedEmail.isNotEmpty) {
        await prefs.setString(Variables.prefEmail, resolvedEmail);
      }
      fullName.value = fullname;
      userEmail.value = resolvedEmail.isEmpty ? null : resolvedEmail;

      final savedRole = prefs.getString(Variables.prefUserRole);
      userRole.value = savedRole;

      // Set isAuthenticated AFTER all state (role, subscription, hasTraxroot)
      // is ready, so RootGate renders NavBar with the correct role.
      isAuthenticated.value = true;

      _initializeFcm();

      ApiClient.resetLogoutFlag();

      if (!context.mounted) return;

      _preloadTraxrootData();

      AppFeedback.success('Logged in.');

      Get.offAll(() => const NavBar());
    } catch (e) {
      // Surface the failure to the caller (the login page) so it can show an
      // inline error message — mirroring the four-wheels dispatch login —
      // instead of swallowing it here and rebuilding the page.
      String errorMessage = "Couldn't log in. Try again.";
      final exceptionMessage = e.toString();
      log(exceptionMessage, name: 'Login', level: 900);
      if (exceptionMessage.startsWith('Exception: ')) {
        errorMessage = exceptionMessage.substring('Exception: '.length);
      }
      throw Exception(errorMessage);
    }
  }

  bool _loggingOut = false;

  /// Logs out the user and clears all data.
  ///
  /// Removes stored credentials, clears cached data in controllers, and
  /// redirects the user to the login page. The single 2W logout path: the
  /// Profile button, every 401 and the subscription-mismatch check all land
  /// here. [notice] (e.g. "Session expired") is shown over the chooser.
  Future<void> logout({String? notice}) async {
    // Several requests can 401 at once; only the first one logs out. One
    // that arrives after the logout finished finds nobody signed in: running
    // it again would repeat the whole teardown and put its "Session expired"
    // over the notice the real reason left (a subscription change).
    if (_loggingOut || !isAuthenticated.value) return;
    _loggingOut = true;
    try {
      await _logout();
    } finally {
      _loggingOut = false;
    }
    if (notice != null && Get.isRegistered<DispatchNoticeController>()) {
      Get.find<DispatchNoticeController>().error(notice);
    }
  }

  /// Deletes this device's push token. Replaceable so tests need no Firebase.
  @visibleForTesting
  Future<void> Function() deleteFcmToken =
      () => FirebaseMessaging.instance.deleteToken();

  Future<void> _logout() async {
    // Clear FCM token so device stops receiving notifications — unless a
    // four-wheels session is signed in on this device: it uses the same
    // token, and deleting it would silently stop that session's job pushes.
    // The server forgets the two-wheels user's copy at logout either way.
    try {
      final fourWheelsSignedIn = Get.isRegistered<DispatchAuthController>() &&
          Get.find<DispatchAuthController>().isAuthenticated.value;
      if (!fourWheelsSignedIn) await deleteFcmToken();
      FirebaseMessangingRemoteDatasource().reset();
    } catch (_) {}

    // Call server-side logout + clear SharedPreferences
    try {
      await AuthRemoteDataSource().logout();
    } catch (_) {}

    // Clear secure storage
    await _storage.deleteAll();
    apiKey.value = '';
    isAuthenticated.value = false;
    userRole.value = null;

    // Clear Traxroot token cache
    await TraxrootAuthDatasource().clearCachedToken();

    // Clear controller caches
    try {
      if (Get.isRegistered<HomeController>()) {
        Get.delete<HomeController>();
      }
    } catch (_) {}

    try {
      if (Get.isRegistered<VehiclesController>()) {
        Get.delete<VehiclesController>();
      }
    } catch (_) {}

    try {
      if (Get.isRegistered<JobsController>()) {
        Get.delete<JobsController>();
      }
    } catch (_) {}

    // Drop the cached profile so a re-login fetches fresh data.
    try {
      if (Get.isRegistered<ProfileController>()) {
        Get.delete<ProfileController>();
      }
    } catch (_) {}

    // Clear offline data to prevent data leaking between users
    try {
      await OfflineQueueRepository().deleteAll();
      await JobCacheRepository().clearAll();
    } catch (_) {}

    // Redirect to the welcome chooser (not straight to a login page) so the
    // chooser always sits beneath the login pages — that lets their back
    // action simply pop and reverse the slide transition.
    // Fade, not the forward slide: signing out is going back.
    Get.offAll(() => const LoginChooserPage(), transition: Transition.fade);
  }

  void _initializeFcm() {
    Future.microtask(() async {
      try {
        await FirebaseMessangingRemoteDatasource().initialize();
      } catch (e) {
        log('FCM initialization failed: $e', name: 'AuthController', level: 900);
      }
    });
  }

  void _preloadTraxrootData() {
    final authDatasource = TraxrootAuthDatasource();
    final objectsDatasource = TraxrootObjectsDatasource(authDatasource);
    final internalDatasource = TraxrootInternalDatasource();

    Future.wait([
          objectsDatasource.getObjects().catchError((e) {
            log('Preload getObjects failed: $e', name: 'LoginPage', level: 900);
            return <TraxrootObjectModel>[];
          }),
          objectsDatasource.getObjectIcons().catchError((e) {
            log(
              'Preload getObjectIcons failed: $e',
              name: 'LoginPage',
              level: 900,
            );
            return <TraxrootIconModel>[];
          }),
          objectsDatasource.getObjectGroups().catchError((e) {
            log(
              'Preload getObjectGroups failed: $e',
              name: 'LoginPage',
              level: 900,
            );
            return <TraxrootObjectGroupModel>[];
          }),
          objectsDatasource.getAllObjectsStatus().catchError((e) {
            log(
              'Preload getAllObjectsStatus failed: $e',
              name: 'LoginPage',
              level: 900,
            );
            return <TraxrootObjectStatusModel>[];
          }),
          objectsDatasource.getDrivers().catchError((e) {
            log('Preload getDrivers failed: $e', name: 'LoginPage', level: 900);
            return <TraxrootDriverModel>[];
          }),
          internalDatasource.getGeozones().catchError((e) {
            log(
              'Preload getGeozones failed: $e',
              name: 'LoginPage',
              level: 900,
            );
            return <TraxrootGeozoneModel>[];
          }),
          internalDatasource.getGeozoneIcons().catchError((e) {
            log(
              'Preload getGeozoneIcons failed: $e',
              name: 'LoginPage',
              level: 900,
            );
            return <TraxrootIconModel>[];
          }),
        ])
        .then((_) {
          log(
            'Traxroot data preloading completed',
            name: 'LoginPage',
            level: 800,
          );
        })
        .catchError((e) {
          log(
            'Traxroot data preloading error: $e',
            name: 'LoginPage',
            level: 1000,
          );
        });
  }
}
