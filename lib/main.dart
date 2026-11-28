import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import 'app/app.dart';
import 'core/database/app_database.dart';
import 'core/network/connectivity_service.dart';
import 'core/notifications/notification_service.dart';
import 'core/security/auth_service.dart';
import 'core/sync/clinic_sync_controller.dart';
import 'core/sync/sync_service.dart';
import 'core/utils/constants.dart';
import 'features/auth/data/auth_repository.dart';
import 'features/caregiver/data/caregiver_repository.dart';
import 'features/dashboard/data/dashboard_repository.dart';
import 'features/patient/data/adherence_repository.dart';
import 'features/patient/data/dose_window_monitor.dart';
import 'features/patient/data/patient_repository.dart';
import 'features/patient_management/data/patient_mgmt_repository.dart';
import 'features/reminders/data/reminder_repository.dart';
import 'features/reports/data/report_repository.dart';
import 'features/risk_assessment/domain/risk_engine.dart';
import 'firebase_options.dart';
import 'providers/locale_provider.dart';
import 'providers/session_provider.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);

  if (kFirebaseConfigured) {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  }

  final db = AppDatabase();
  final connectivity = ConnectivityService();
  final riskEngine = RiskEngine(
    logsDao: db.adherenceLogsDao,
    patientsDao: db.patientsDao,
  );
  // Connectivity is handed in so a sync can skip quietly when the device is
  // offline, rather than waiting on a Firestore timeout. recalculateRisk is
  // the hook SyncService uses after a pull brings down dose logs this device
  // had not seen — the risk summary on a patient row is a cache of their
  // history, and a stale one is what the dashboard would otherwise triage on.
  final syncService = SyncService(
    db: db,
    connectivity: connectivity,
    recalculateRisk: (patientId) => riskEngine.calculate(patientId),
  );

  // Built before the repositories so PatientMgmtRepository can enforce the
  // worker-only rule on destructive operations.
  final session = SessionProvider();

  final patientRepo = PatientRepository(db: db);
  // syncService is injected so a logged dose is pushed as soon as it happens,
  // instead of waiting for the device to go offline and back online.
  final adherenceRepo = AdherenceRepository(
    db: db,
    riskEngine: riskEngine,
    sync: syncService,
  );
  final dashboardRepo = DashboardRepository(db: db);
  final authRepo = AuthRepository(db: db, connectivity: connectivity);
  final patientMgmtRepo = PatientMgmtRepository(db: db, session: session);
  final reportRepo = ReportRepository(db: db);
  final reminderRepo = ReminderRepository(db: db);
  final caregiverRepo = CaregiverRepository(db: db);
  final doseWindowMonitor = DoseWindowMonitor(adherence: adherenceRepo);
  final clinicSync =
      ClinicSyncController(sync: syncService, session: session);

  // Restore previous session if one was saved on disk.
  final savedSession = await AuthService.loadSession();
  int? restoredPatientId;
  bool restoredWorker = false;
  if (savedSession != null) {
    if (savedSession.role == 'patient' && savedSession.patientId != null) {
      final patient =
          await db.patientsDao.getPatientById(savedSession.patientId!);
      if (patient != null) {
        session.signInAsPatient(savedSession.patientId!);
        restoredPatientId = savedSession.patientId!;
      } else {
        // Local DB was cleared — discard stale session file.
        await AuthService.clearSession();
      }
    } else if (savedSession.role == 'worker' &&
        savedSession.workerId != null) {
      // Workers are stored in Firestore; trust the session file on startup.
      session.signInAsWorker(
        savedSession.workerId!,
        clinicName: savedSession.workerClinicName,
        fullName: savedSession.workerFullName,
      );
      restoredWorker = true;
    }
  }

  _listenAndSync(connectivity, syncService);

  // Nothing may wait for a connectivity transition to move data: on a device
  // that is already online and stays that way, that event never arrives.
  // Neither call is awaited — the first frame must not block on the network.
  if (restoredWorker) {
    // Pushes this worker's queued work, then pulls their whole clinic. The
    // screens render the pull's progress themselves.
    clinicSync.start();
  } else {
    // A patient, or nobody signed in yet: push whatever is queued and take
    // down anything that changed while the app was shut.
    unawaited(syncService.sync());
  }

  // Close any dose windows that elapsed while the app was shut, before the
  // UI starts, so the home screen shows correct missed counts immediately.
  // start() runs a pass right away and then keeps checking on a timer, so a
  // window closing mid-session is caught without a restart.
  if (restoredPatientId != null) {
    doseWindowMonitor.start(restoredPatientId);
  }

  runApp(
    MultiProvider(
      providers: [
        Provider<AppDatabase>.value(value: db),
        Provider<ConnectivityService>.value(value: connectivity),
        Provider<SyncService>.value(value: syncService),
        Provider<RiskEngine>.value(value: riskEngine),
        Provider<PatientRepository>.value(value: patientRepo),
        Provider<AdherenceRepository>.value(value: adherenceRepo),
        Provider<DashboardRepository>.value(value: dashboardRepo),
        Provider<AuthRepository>.value(value: authRepo),
        Provider<PatientMgmtRepository>.value(value: patientMgmtRepo),
        Provider<ReportRepository>.value(value: reportRepo),
        Provider<ReminderRepository>.value(value: reminderRepo),
        Provider<CaregiverRepository>.value(value: caregiverRepo),
        Provider<DoseWindowMonitor>.value(value: doseWindowMonitor),
        ChangeNotifierProvider.value(value: clinicSync),
        ChangeNotifierProvider.value(value: session),
        ChangeNotifierProvider(create: (_) => LocaleProvider()),
      ],
      child: const MedAdhereApp(),
    ),
  );

  // Initialise notifications after the first frame so timezone data loading
  // does not delay the splash/first screen render.
  _initNotificationsBackground(db: db, restoredPatientId: restoredPatientId);
}

Future<void> _initNotificationsBackground({
  required AppDatabase db,
  int? restoredPatientId,
}) async {
  await NotificationService.initialize();
  if (restoredPatientId != null) {
    await NotificationService.scheduleAllForPatient(
      db: db,
      patientId: restoredPatientId,
    );
  }
}

void _listenAndSync(ConnectivityService connectivity, SyncService sync) {
  var wasOffline = false;
  connectivity.onConnectivityChanged.listen((isOnline) {
    if (isOnline && wasOffline) sync.sync();
    wasOffline = !isOnline;
  });
}
