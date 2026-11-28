import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';

import '../../../core/database/app_database.dart';
import '../../../core/notifications/notification_service.dart';
import '../../../core/utils/constants.dart';
import '../../../providers/session_provider.dart';

/// Data for updating one medication's schedule from MedicationScheduleScreen.
class MedScheduleEntry {
  final int? existingId; // null = new medication to insert
  final String name;
  final String dosage;
  final List<String> times; // HH:mm strings
  final bool active;

  const MedScheduleEntry({
    this.existingId,
    required this.name,
    required this.dosage,
    required this.times,
    required this.active,
  });
}

/// Data for one medication + its reminder times collected from the UI.
class MedicationRegistrationData {
  final String name;
  final String dosage;
  final int timesPerDay;
  final List<String> reminderTimes; // HH:mm strings

  const MedicationRegistrationData({
    required this.name,
    required this.dosage,
    required this.timesPerDay,
    required this.reminderTimes,
  });
}

/// Returned by [PatientMgmtRepository.registerPatient].
sealed class RegistrationResult {
  const RegistrationResult();
}

final class RegistrationSuccess extends RegistrationResult {
  final int patientId;
  final String activationCode;
  const RegistrationSuccess({
    required this.patientId,
    required this.activationCode,
  });
}

final class RegistrationFailure extends RegistrationResult {
  final String message;
  const RegistrationFailure(this.message);
}

/// Outcome of [PatientMgmtRepository.deletePatient].
sealed class DeletionResult {
  const DeletionResult();
}

/// The patient is gone locally. [remoteCleared] is true when the Firestore
/// documents went with them, false when the device was offline (or the write
/// failed) and the cleanup was queued in `pending_deletions` for SyncService.
final class DeletionSuccess extends DeletionResult {
  final bool remoteCleared;
  const DeletionSuccess({required this.remoteCleared});
}

final class DeletionFailure extends DeletionResult {
  final String message;
  const DeletionFailure(this.message);
}

/// Handles healthcare-worker operations: registering patients, saving their
/// medication schedules, and deleting patients, across both the local Drift DB
/// and Firestore.
class PatientMgmtRepository {
  final AppDatabase _db;
  final SessionProvider _session;
  final FirebaseFirestore? _firestore;

  PatientMgmtRepository({
    required AppDatabase db,
    required SessionProvider session,
  })  : _db = db,
        _session = session,
        _firestore = _resolveFirestore();

  /// Resolves the Firestore instance, or null when it is unavailable.
  ///
  /// `FirebaseFirestore.instance` throws if `Firebase.initializeApp` has not
  /// run, which is the case under `flutter test`. Treating that as "no
  /// remote" keeps the repository constructible without Firebase and lets
  /// every write fall back to its offline path, rather than failing at
  /// construction. Kept as a field, not a getter, so null-checks on
  /// `_firestore` still promote.
  static FirebaseFirestore? _resolveFirestore() {
    if (!kFirebaseConfigured) return null;
    try {
      return FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  // ── Public API ─────────────────────────────────────────────────────────────

  /// Registers a new patient record, saves medications and reminders, and
  /// pushes everything to Firestore.  Returns the activation code that the
  /// worker should hand to the patient.
  Future<RegistrationResult> registerPatient({
    required String fullName,
    required String clinicCode,
    required String conditions,
    String? clinicName,
    String? caregiverPhone,
    required List<MedicationRegistrationData> medications,
  }) async {
    try {
      final code = await _generateUniqueActivationCode();
      final now = DateTime.now();
      final caregiver =
          (caregiverPhone == null || caregiverPhone.isEmpty) ? null : caregiverPhone;
      final resolvedClinicName =
          (clinicName == null || clinicName.isEmpty) ? null : clinicName;

      // 1. Persist patient locally.
      final patientId = await _db.patientsDao.insertPatient(
        PatientsCompanion(
          registrationCode: Value(clinicCode),
          fullName: Value(fullName),
          phoneNumber: const Value(''),
          dateOfBirth: const Value(''),
          gender: const Value('other'),
          pinHash: const Value(''),
          caregiverPhone: Value(caregiver),
          clinicName: Value(resolvedClinicName),
          activationCode: Value(code),
          conditions: Value(conditions.isEmpty ? null : conditions),
          isActivated: const Value(false),
          isSynced: const Value(false),
        ),
      );

      // 2. Persist medications + reminders locally.
      for (final med in medications) {
        final medId = await _db.medicationsDao.insertMedication(
          MedicationsCompanion(
            patientId: Value(patientId),
            name: Value(med.name),
            dosage: Value(med.dosage),
            frequency: Value(med.timesPerDay == 1 ? 'daily' : 'custom'),
            customTimes: Value(med.reminderTimes.join(',')),
            startDate: Value(now.toIso8601String().substring(0, 10)),
            isSynced: const Value(false),
          ),
        );

        for (final time in med.reminderTimes) {
          await _db.remindersDao.insertReminder(
            RemindersCompanion(
              patientId: Value(patientId),
              medicationId: Value(medId),
              scheduledTime: Value(time),
              isSynced: const Value(false),
            ),
          );
        }
      }

      // 3. Push to Firestore immediately so the patient can activate right away.
      if (_firestore != null) {
        await _pushRegistrationToFirestore(
          patientId: patientId,
          fullName: fullName,
          clinicCode: clinicCode,
          clinicName: resolvedClinicName,
          conditions: conditions,
          caregiverPhone: caregiver,
          activationCode: code,
        );
      }

      return RegistrationSuccess(patientId: patientId, activationCode: code);
    } catch (e) {
      return RegistrationFailure(e.toString());
    }
  }

  // ── Schedule management ────────────────────────────────────────────────────

  /// Load a patient by local DB id.
  Future<Patient?> getPatientById(int id) => _db.patientsDao.getPatientById(id);

  /// Load a patient by their registration / clinic code.
  Future<Patient?> getPatientByRegistrationCode(String code) =>
      _db.patientsDao.getPatientByRegistrationCode(code);

  /// Load all medications + their reminders for a patient.
  Future<List<Medication>> getMedicationsForPatient(int patientId) =>
      _db.medicationsDao.getMedicationsForPatient(patientId);

  Future<List<Reminder>> getRemindersForPatient(int patientId) =>
      _db.remindersDao.getRemindersForPatient(patientId);

  /// Persist an updated medication schedule.
  ///
  /// For existing medications: updates fields + replaces all reminders.
  /// For new entries (existingId == null): inserts medication + reminders.
  /// Medications whose DB ids are in [removedIds] are deactivated (not deleted
  /// so that adherence history is preserved).
  Future<void> saveMedicationSchedule({
    required int patientId,
    required List<MedScheduleEntry> entries,
    required List<int> removedIds,
  }) async {
    await _db.runInTransaction(() async {
      for (final id in removedIds) {
        await _db.medicationsDao.setMedicationActive(id, isActive: false);
        await _db.remindersDao.deactivateRemindersForMedication(id);
      }

      for (final entry in entries) {
        int medId;
        final now = DateTime.now();

        if (entry.existingId != null) {
          medId = entry.existingId!;
          await _db.medicationsDao.updateMedicationFields(
            medId,
            MedicationsCompanion(
              name: Value(entry.name),
              dosage: Value(entry.dosage),
              frequency: Value(
                  entry.times.length == 1 ? 'daily' : 'custom'),
              customTimes: Value(entry.times.join(',')),
              isActive: Value(entry.active),
              isSynced: const Value(false),
              updatedAt: Value(now),
            ),
          );
          // Replace reminders: delete old, insert new
          await _db.remindersDao.deleteRemindersForMedication(medId);
        } else {
          medId = await _db.medicationsDao.insertMedication(
            MedicationsCompanion(
              patientId: Value(patientId),
              name: Value(entry.name),
              dosage: Value(entry.dosage),
              frequency: Value(
                  entry.times.length == 1 ? 'daily' : 'custom'),
              customTimes: Value(entry.times.join(',')),
              startDate: Value(now.toIso8601String().substring(0, 10)),
              isActive: Value(entry.active),
              isSynced: const Value(false),
            ),
          );
        }

        if (entry.active) {
          for (final time in entry.times) {
            await _db.remindersDao.insertReminder(
              RemindersCompanion(
                patientId: Value(patientId),
                medicationId: Value(medId),
                scheduledTime: Value(time),
                isActive: const Value(true),
                isSynced: const Value(false),
              ),
            );
          }
        }
      }

      // Mark patient as unsynced so sync picks up the schedule change
      await _db.patientsDao.updatePatientFields(
        patientId,
        PatientsCompanion(
          isSynced: const Value(false),
          updatedAt: Value(DateTime.now()),
        ),
      );
    });
  }

  // ── Deletion ───────────────────────────────────────────────────────────────

  /// Permanently deletes [patientId] and everything belonging to them.
  ///
  /// Only a signed-in healthcare worker may do this. The `/worker/*` route
  /// guard already keeps patients off the calling screens, but the check is
  /// repeated here so the rule holds for any future caller too. It throws
  /// rather than using `assert`, because `assert` is stripped from release
  /// builds and this operation is irreversible.
  ///
  /// Local work happens in a single transaction:
  ///   1. read the patient's reminders (and activation code) while they still
  ///      exist, since the cascade is about to remove them,
  ///   2. cancel every scheduled notification by its stored notification ID,
  ///   3. queue the remote cleanup in `pending_deletions`,
  ///   4. delete the patient row, letting the existing foreign key cascades
  ///      take their medications, reminders and adherence logs.
  ///
  /// Firestore is handled *after* the transaction commits — network I/O has no
  /// place inside a DB transaction, and the local delete must not be held
  /// hostage to connectivity. When the remote delete succeeds the queue entry
  /// is marked synced; when it fails the entry stays pending and SyncService
  /// retries on the next online transition.
  Future<DeletionResult> deletePatient(int patientId) async {
    if (!_session.isWorker) {
      throw StateError(
        'Only a healthcare worker may delete a patient '
        '(current role: ${_session.role?.name ?? 'none'}).',
      );
    }

    try {
      final patient = await _db.patientsDao.getPatientById(patientId);
      if (patient == null) {
        return const DeletionFailure('Patient not found.');
      }
      final activationCode = patient.activationCode;

      await _db.runInTransaction(() async {
        // Cancel notifications before the cascade removes the rows holding
        // their IDs — afterwards there is no way to address them.
        //
        // Best-effort per reminder: a failed cancel is logged and skipped
        // rather than aborting the delete. A stale notification pointing at a
        // patient who no longer exists is a far smaller problem than a
        // patient the worker cannot remove, and the OS drops it on the next
        // reschedule anyway.
        final reminders = await _db.remindersDao
            .getRemindersWithNotificationId(patientId);
        for (final r in reminders) {
          final notificationId = r.notificationId;
          if (notificationId == null) continue;
          try {
            await NotificationService.cancelReminder(notificationId);
          } catch (e) {
            debugPrint(
              '[PatientMgmt] Could not cancel notification $notificationId: $e',
            );
          }
        }

        // Queue the remote cleanup while the data to drive it is still known.
        await _db.pendingDeletionsDao.enqueue(
          PendingDeletionsCompanion(
            patientId: Value(patientId),
            activationCode: Value(activationCode),
            deletedAt: Value(DateTime.now()),
            isSynced: const Value(false),
          ),
        );

        // Cascades remove medications, reminders and adherence_logs.
        await _db.patientsDao.deletePatient(patientId);
      });

      debugPrint('[PatientMgmt] Deleted patient $patientId locally.');

      // Mirror to Firestore when possible; stay queued when not.
      final remoteCleared = await _deleteFromFirestore(
        patientId: patientId,
        activationCode: activationCode,
      );

      if (remoteCleared) {
        final queued = await _db.pendingDeletionsDao.getUnsynced();
        for (final d in queued.where((d) => d.patientId == patientId)) {
          await _db.pendingDeletionsDao.markAsSynced(d.id);
        }
      }

      return DeletionSuccess(remoteCleared: remoteCleared);
    } catch (e) {
      return DeletionFailure('Could not delete patient: $e');
    }
  }

  /// Removes a patient's Firestore documents. Returns false when the work
  /// could not be done (offline, Firebase not configured, or a failed write),
  /// leaving the `pending_deletions` entry for SyncService to retry.
  ///
  /// Child documents are found by their `patientId` field rather than by ID,
  /// because the local rows that carried those IDs are already gone.
  Future<bool> _deleteFromFirestore({
    required int patientId,
    required String? activationCode,
  }) async {
    final fs = _firestore;
    if (fs == null) return false;

    try {
      final batch = fs.batch();

      batch.delete(fs.collection(kColPatients).doc(patientId.toString()));

      for (final col in [
        kColMedications,
        kColReminders,
        kColAdherenceLogs,
      ]) {
        final snap = await fs
            .collection(col)
            .where('patientId', isEqualTo: patientId)
            .get();
        for (final doc in snap.docs) {
          batch.delete(doc.reference);
        }
      }

      if (activationCode != null && activationCode.isNotEmpty) {
        batch.delete(fs.collection(kColActivationCodes).doc(activationCode));
      }

      await batch.commit();
      debugPrint(
        '[PatientMgmt] Cleared Firestore documents for patient $patientId.',
      );
      return true;
    } catch (e) {
      debugPrint(
        '[PatientMgmt] Firestore cleanup for patient $patientId deferred: $e',
      );
      return false;
    }
  }

  // ── Helpers ────────────────────────────────────────────────────────────────

  /// Returns a 5-digit string that does not yet exist in the
  /// Firestore activation_codes collection.  Retries up to 10 times.
  Future<String> _generateUniqueActivationCode() async {
    final rand = Random.secure();
    for (int i = 0; i < 10; i++) {
      final code = (10000 + rand.nextInt(90000)).toString();
      if (_firestore == null) return code; // offline: skip uniqueness check
      final doc =
          await _firestore.collection(kColActivationCodes).doc(code).get();
      if (!doc.exists) return code;
    }
    throw Exception(
      'Could not generate a unique activation code after 10 attempts.',
    );
  }

  /// Writes the patient, activation code, medications, and reminders to
  /// Firestore and marks the corresponding Drift rows as synced.
  Future<void> _pushRegistrationToFirestore({
    required int patientId,
    required String fullName,
    required String clinicCode,
    String? clinicName,
    required String conditions,
    required String? caregiverPhone,
    required String activationCode,
  }) async {
    final fs = _firestore!;
    final serverNow = FieldValue.serverTimestamp();

    // Batch 1: patient document + activation code document.
    final batch1 = fs.batch();

    batch1.set(
      fs.collection(kColPatients).doc(patientId.toString()),
      {
        'localId': patientId,
        'registrationCode': clinicCode,
        'fullName': fullName,
        'conditions': conditions,
        'caregiverPhone': caregiverPhone,
        'clinicName': ?clinicName,
        'riskLevel': kRiskLow,
        'activationCode': activationCode,
        'isActivated': false,
        'activatedAt': null,
        'createdAt': serverNow,
        'updatedAt': serverNow,
      },
      SetOptions(merge: true),
    );

    // activation_codes/{code} — doc ID is the code itself for O(1) lookup.
    batch1.set(
      fs.collection(kColActivationCodes).doc(activationCode),
      {
        'patientFirestoreDocId': patientId.toString(),
        'fullName': fullName,
        'clinicCode': clinicCode,
        'conditions': conditions,
        'isActivated': false,
        'activatedAt': null,
        'createdAt': serverNow,
      },
    );

    await batch1.commit();
    // The document id is this row's identity on every other device, so record
    // it now rather than waiting for SyncService to push the row again.
    await _db.patientsDao.setRemoteId(patientId, patientId.toString());
    await _db.patientsDao.markAsSynced(patientId);

    // Batch 2: medications.
    final meds = await _db.medicationsDao.getMedicationsForPatient(patientId);
    if (meds.isNotEmpty) {
      final batch2 = fs.batch();
      for (final m in meds) {
        batch2.set(
          fs.collection(kColMedications).doc(m.id.toString()),
          {
            'localId': m.id,
            'patientId': patientId,
            'patientRemoteId': patientId.toString(),
            'name': m.name,
            'dosage': m.dosage,
            'frequency': m.frequency,
            'customTimes': m.customTimes,
            'startDate': m.startDate,
            'isActive': m.isActive,
            'createdAt': serverNow,
            'updatedAt': serverNow,
          },
          SetOptions(merge: true),
        );
      }
      await batch2.commit();
      for (final m in meds) {
        await _db.medicationsDao.setRemoteId(m.id, m.id.toString());
        await _db.medicationsDao.markAsSynced(m.id);
      }
    }

    // Batch 3: reminders.
    final reminders =
        await _db.remindersDao.getRemindersForPatient(patientId);
    if (reminders.isNotEmpty) {
      final batch3 = fs.batch();
      for (final r in reminders) {
        batch3.set(
          fs.collection(kColReminders).doc(r.id.toString()),
          {
            'localId': r.id,
            'patientId': patientId,
            'patientRemoteId': patientId.toString(),
            'medicationId': r.medicationId,
            'medicationRemoteId': r.medicationId.toString(),
            'scheduledTime': r.scheduledTime,
            'graceMinutes': r.graceMinutes,
            'deliveryChannel': r.deliveryChannel,
            'isActive': r.isActive,
            'createdAt': serverNow,
            'updatedAt': serverNow,
          },
          SetOptions(merge: true),
        );
      }
      await batch3.commit();
      for (final r in reminders) {
        await _db.remindersDao.setRemoteId(r.id, r.id.toString());
        await _db.remindersDao.markAsSynced(r.id);
      }
    }
  }
}
