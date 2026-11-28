import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';

// kDefaultGraceMinutes is referenced by the generated part file: drift copies
// a column's default expression verbatim, so the symbol must be in scope here.
import '../utils/constants.dart';
import 'daos/adherence_logs_dao.dart';
import 'daos/medications_dao.dart';
import 'daos/pending_deletions_dao.dart';
import 'daos/patients_dao.dart';
import 'daos/reminders_dao.dart';
import 'tables/adherence_logs_table.dart';
import 'tables/medications_table.dart';
import 'tables/pending_deletions_table.dart';
import 'tables/patients_table.dart';
import 'tables/reminders_table.dart';

part 'app_database.g.dart';

/// The single Drift database instance for the entire app.
///
/// Created once in main.dart and provided to the widget tree via Provider.
/// All feature repositories receive this via constructor injection —
/// nothing accesses the DAOs directly except through a repository.
///
/// Schema version history:
///   v1 — initial schema: patients, medications, reminders, adherence_logs
///   v6 — reminders.grace_minutes (per-dose grace window)
///   v7 — pending_deletions (patient deletions awaiting remote cleanup)
///   v8 — remote_id on patients, medications, reminders, adherence_logs
///        (stable cross-device identity for sync)
@DriftDatabase(
  tables: [
    Patients,
    Medications,
    Reminders,
    AdherenceLogs,
    PendingDeletions,
  ],
  daos: [
    PatientsDao,
    MedicationsDao,
    RemindersDao,
    AdherenceLogsDao,
    PendingDeletionsDao,
  ],
)
class AppDatabase extends _$AppDatabase {
  /// Standard constructor — opens (or creates) the SQLite file on disk.
  AppDatabase() : super(_openConnection());

  /// Named constructor for injecting a test executor.
  /// Usage in tests:
  ///   final db = AppDatabase.forTesting(NativeDatabase.memory());
  AppDatabase.forTesting(super.executor);

  // ─── Schema version ───────────────────────────────────────────────────────

  @override
  int get schemaVersion => 8;

  // ─── Migrations ───────────────────────────────────────────────────────────

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      // Create all tables defined in @DriftDatabase(tables: [...])
      await m.createAll();
    },
    onUpgrade: (m, from, to) async {
      // v2: activation code + conditions fields added to patients.
      if (from < 2) {
        await m.addColumn(patients, patients.activationCode);
        await m.addColumn(patients, patients.isActivated);
        await m.addColumn(patients, patients.activatedAt);
        await m.addColumn(patients, patients.conditions);
      }
      // v3: risk summary fields added to patients.
      if (from < 3) {
        await m.addColumn(patients, patients.riskScore);
        await m.addColumn(patients, patients.adherencePercentage30Days);
        await m.addColumn(patients, patients.takenDoses30Days);
        await m.addColumn(patients, patients.missedDoses30Days);
        await m.addColumn(patients, patients.lastAdherenceLogAt);
      }
      // v4: clinic name field added to patients for clinic-level filtering.
      if (from < 4) {
        await m.addColumn(patients, patients.clinicName);
      }
      // v5: caregiver relationship label added to patients.
      if (from < 5) {
        await m.addColumn(patients, patients.caregiverRelationship);
      }
      // v6: per-reminder dose grace window. Existing rows take the column
      // default (kDefaultGraceMinutes), so every dose keeps a window.
      if (from < 6) {
        await m.addColumn(reminders, reminders.graceMinutes);
      }
      // v7: queue of patient deletions awaiting Firestore cleanup.
      if (from < 7) {
        await m.createTable(pendingDeletions);
      }
      // v8: Firestore document id on every synced table. Existing rows are
      // left null — SyncService backfills each one the first time it pushes
      // or matches the row against an incoming document, so a device that
      // upgrades keeps its data and gains cross-device identity gradually.
      if (from < 8) {
        await m.addColumn(patients, patients.remoteId);
        await m.addColumn(medications, medications.remoteId);
        await m.addColumn(reminders, reminders.remoteId);
        await m.addColumn(adherenceLogs, adherenceLogs.remoteId);
      }
    },
    beforeOpen: (details) async {
      // Enable foreign key enforcement — SQLite disables this by default.
      // Must be set before any queries run, hence beforeOpen.
      await customStatement('PRAGMA foreign_keys = ON');

      // Enable WAL mode for better concurrent read performance.
      await customStatement('PRAGMA journal_mode = WAL');
    },
  );

  // ─── Convenience transaction helper ───────────────────────────────────────

  /// Wrap multiple DAO calls in a single atomic transaction.
  ///
  /// Use this in repositories when two or more tables must be updated
  /// together — e.g. deactivating a medication AND its reminders:
  ///
  /// ```dart
  /// await db.runInTransaction(() async {
  ///   await db.medicationsDao.setMedicationActive(id, isActive: false);
  ///   await db.remindersDao.deactivateRemindersForMedication(id);
  /// });
  /// ```
  Future<T> runInTransaction<T>(Future<T> Function() action) =>
      transaction(action);
}

// ─── Database connection ─────────────────────────────────────────────────────

/// Opens the SQLite database file.
/// drift_flutter's driftDatabase helper resolves the correct file path
/// per platform automatically — no manual path_provider calls needed.
QueryExecutor _openConnection() {
  return driftDatabase(name: 'mzansi_meds_db');
}