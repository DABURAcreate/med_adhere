import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../database/app_database.dart';
import '../network/connectivity_service.dart';
import '../utils/constants.dart';
import 'conflict_resolver.dart';

/// Summary returned after each sync attempt.
class SyncResult {
  final bool success;
  final int pushed;
  final int pulled;

  /// Patient deletions mirrored to Firestore during this cycle.
  final int deleted;

  final String? error;
  final bool skipped; // true when the cycle did not run at all

  /// True when the cycle was skipped because the device has no network.
  /// Not a failure: the rows stay `isSynced = false` and go up next time.
  final bool offline;

  const SyncResult._({
    required this.success,
    this.pushed = 0,
    this.pulled = 0,
    this.deleted = 0,
    this.error,
    this.skipped = false,
    this.offline = false,
  });

  factory SyncResult.notConfigured() =>
      const SyncResult._(success: true, skipped: true);

  factory SyncResult.offline() =>
      const SyncResult._(success: true, skipped: true, offline: true);

  factory SyncResult.success({
    required int pushed,
    required int pulled,
    int deleted = 0,
  }) =>
      SyncResult._(
        success: true,
        pushed: pushed,
        pulled: pulled,
        deleted: deleted,
      );

  factory SyncResult.failure(String message) =>
      SyncResult._(success: false, error: message);
}

/// Why a clinic pull did not run.
enum ClinicPullSkipReason {
  /// No network. The caller should keep showing whatever is already local.
  offline,

  /// Firebase is not configured in this build.
  notConfigured,

  /// The signed-in worker has no clinic name, so there is nothing to scope the
  /// query to. Patients are stamped with a clinic at registration; without one
  /// there is no way to ask Firestore which patients are this worker's.
  noClinic,
}

/// Outcome of [SyncService.pullClinicPatients].
sealed class ClinicPullResult {
  const ClinicPullResult();
}

/// The pull ran. [patients] is how many patient documents the clinic has,
/// [records] how many local rows were actually inserted or updated.
class ClinicPullSuccess extends ClinicPullResult {
  final int patients;
  final int records;
  final DateTime at;

  const ClinicPullSuccess({
    required this.patients,
    required this.records,
    required this.at,
  });
}

/// The pull did not run, for a reason that is not an error.
class ClinicPullSkipped extends ClinicPullResult {
  final ClinicPullSkipReason reason;

  const ClinicPullSkipped(this.reason);
}

/// The pull ran and failed. Local data is untouched.
class ClinicPullFailure extends ClinicPullResult {
  final String message;

  const ClinicPullFailure(this.message);
}

/// Result of resolving one incoming document against the local database:
/// which local row it landed on, and whether anything was actually written.
typedef UpsertOutcome = ({int localId, bool changed});

/// Firestore allows at most 30 values in a `whereIn` clause; 10 is the limit
/// older server versions enforced, so chunking at 10 is safe everywhere and
/// still collapses a clinic's child lookups into a handful of round trips.
const int _kWhereInChunk = 10;

/// Bidirectional sync between Drift (SQLite) and Cloud Firestore.
///
/// Push: uploads every row flagged isSynced=false to Firestore, then marks
///       those rows as synced.
///
/// Pull: queries Firestore for documents updated after the last successful
///       sync timestamp, applies last-write-wins conflict resolution, and
///       updates the local Drift rows.
///
/// Clinic pull: [pullClinicPatients] ignores the watermark and fetches a whole
///       clinic, inserting rows this device has never seen. That is what makes
///       a worker's second device usable — [sync]'s pull only refreshes rows
///       that are already held.
///
/// ## Identity across devices
///
/// Local ids are per-device autoincrement values, so they cannot identify a
/// row anywhere but the device that created it: patient 3 on one worker's
/// phone is a different person from patient 3 on another's. Every synced table
/// therefore carries `remoteId`, the Firestore document id, and that is what
/// an incoming document is matched on. A row whose `remoteId` is still null is
/// matched by natural key instead — a patient's registration code, a
/// medication's name and start date, a reminder's time of day, a log's dose
/// slot — and has its `remoteId` backfilled, so databases that predate the
/// column heal as they sync.
///
/// Note: patient PIN hashes are never pulled into local rows. A patient's own
///       device gets its hash from the activation flow; no other device needs
///       it, so [upsertPatient] does not read the field at all.
class SyncService {
  final AppDatabase _db;
  final FirebaseFirestore? _firestore;
  final ConnectivityService? _connectivity;
  final Future<void> Function(int patientId)? _recalculateRisk;

  /// [recalculateRisk] is called for each patient whose adherence logs a pull
  /// changed. It is a callback rather than a `RiskEngine` so this stays in
  /// `core/` without reaching up into a feature module; `main.dart` wires it
  /// to `RiskEngine.calculate`.
  SyncService({
    required AppDatabase db,
    ConnectivityService? connectivity,
    Future<void> Function(int patientId)? recalculateRisk,
  })  : _db = db,
        _connectivity = connectivity,
        _recalculateRisk = recalculateRisk,
        _firestore = _resolveFirestore();

  /// Returns the Firestore instance, or null when there isn't one.
  ///
  /// `FirebaseFirestore.instance` throws if Firebase was never initialised —
  /// which is the case in tests, and in any build where startup failed. A null
  /// here means "no remote": every push and pull then takes its offline path
  /// instead of the service being impossible to construct.
  static FirebaseFirestore? _resolveFirestore() {
    if (!kFirebaseConfigured) return null;
    try {
      return FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  // ── Public API ─────────────────────────────────────────────────────────────

  /// Runs a full push-then-pull cycle.
  ///
  /// Safe to call from anywhere and as often as makes sense — on a dose being
  /// logged, at startup, on resume, on a connectivity flip. It returns rather
  /// than throws, and no-ops quickly when there is no backend or no network,
  /// so callers can fire it without awaiting and without a guard of their own.
  Future<SyncResult> sync() async {
    if (!kFirebaseConfigured || _firestore == null) {
      return SyncResult.notConfigured();
    }

    try {
      // Offline is not a failure. Rows keep isSynced = false and the next
      // cycle takes them; attempting the write would only stall on a timeout.
      if (_connectivity != null && !await _connectivity.isConnected) {
        return SyncResult.offline();
      }

      // Deletions go first: pushing rows for a patient who has just been
      // deleted would recreate the very documents the deletion is meant to
      // remove. Running the queue ahead of the normal push keeps the two in
      // the right order.
      final deleted = await _pushDeletions();
      final pushed = await _push();
      final pulled = await _pull();
      await _saveLastSyncTime(DateTime.now());
      return SyncResult.success(
        pushed: pushed,
        pulled: pulled,
        deleted: deleted,
      );
    } catch (e) {
      return SyncResult.failure(e.toString());
    }
  }

  /// Fetches every patient in [clinicName] — and their medications, reminders
  /// and adherence logs — into local SQLite.
  ///
  /// This is the bootstrap a worker's second device needs: [sync]'s pull only
  /// refreshes rows that are already present, so without this a fresh install
  /// shows an empty patient list no matter how often it syncs.
  ///
  /// Unlike [sync] it deliberately ignores the `last_sync.json` watermark. The
  /// question being asked is "what does this clinic have", not "what changed",
  /// and a device that has never held these rows has no useful watermark.
  ///
  /// A local row with `isSynced = false` is never overwritten — the existing
  /// [ConflictResolver] rule stands, so unsent local work always wins.
  ///
  /// [workerId] scopes the last-pull timestamp, so two workers sharing a
  /// device each see when their own clinic was last fetched.
  ///
  /// Caveat: Firestore string equality is case-sensitive, so the clinic name
  /// has to match what was stamped on the patient documents. Local filtering
  /// is more forgiving — see `PatientsDao.getPatientsForClinic`.
  Future<ClinicPullResult> pullClinicPatients(
    String workerId,
    String clinicName,
  ) async {
    // Checked before Firebase: a worker with no clinic has nothing to pull
    // whatever the backend is doing, and should be told that specifically.
    final clinic = clinicName.trim();
    if (clinic.isEmpty) {
      return const ClinicPullSkipped(ClinicPullSkipReason.noClinic);
    }
    if (!kFirebaseConfigured || _firestore == null) {
      return const ClinicPullSkipped(ClinicPullSkipReason.notConfigured);
    }
    if (_connectivity != null && !await _connectivity.isConnected) {
      // Quietly leave the local data showing.
      return const ClinicPullSkipped(ClinicPullSkipReason.offline);
    }

    final fs = _firestore;

    try {
      final patientSnap = await fs
          .collection(kColPatients)
          .where('clinicName', isEqualTo: clinic)
          .get();

      // Patient document id (and legacy localId) → local patients.id.
      final patientKeys = <String, int>{};
      int patients = 0;
      int records = 0;

      for (final doc in patientSnap.docs) {
        final data = doc.data();
        final result = await upsertPatient(doc.id, data, allowInsert: true);
        if (result == null) continue;

        patients++;
        if (result.changed) records++;
        patientKeys[doc.id] = result.localId;
        // Documents written before `patientRemoteId` existed name their parent
        // by the originating device's local id.
        final legacy = data['localId'];
        if (legacy is int) patientKeys[legacy.toString()] = result.localId;
      }

      if (patientKeys.isEmpty) {
        final at = DateTime.now();
        await _saveClinicPullTime(workerId, at);
        debugPrint('[Sync] Clinic "$clinic" has no patients in Firestore.');
        return ClinicPullSuccess(patients: 0, records: 0, at: at);
      }

      // Medications must land before reminders and logs, which reference them.
      final medicationKeys = <String, int>{};
      for (final doc in await _childDocs(kColMedications, patientKeys.keys)) {
        final data = doc.data();
        final localPatientId = patientKeys[_parentKey(data, 'patient')];
        if (localPatientId == null) continue;

        final result = await upsertMedication(
          doc.id,
          data,
          localPatientId: localPatientId,
          allowInsert: true,
        );
        if (result == null) continue;
        if (result.changed) records++;
        medicationKeys[doc.id] = result.localId;
        final legacy = data['localId'];
        if (legacy is int) medicationKeys[legacy.toString()] = result.localId;
      }

      final reminderKeys = <String, int>{};
      for (final doc in await _childDocs(kColReminders, patientKeys.keys)) {
        final data = doc.data();
        final localPatientId = patientKeys[_parentKey(data, 'patient')];
        final localMedicationId = medicationKeys[_parentKey(data, 'medication')];
        if (localPatientId == null || localMedicationId == null) continue;

        final result = await upsertReminder(
          doc.id,
          data,
          localPatientId: localPatientId,
          localMedicationId: localMedicationId,
          allowInsert: true,
        );
        if (result == null) continue;
        if (result.changed) records++;
        reminderKeys[doc.id] = result.localId;
        final legacy = data['localId'];
        if (legacy is int) reminderKeys[legacy.toString()] = result.localId;
      }

      final touched = <int>{};
      for (final doc in await _childDocs(kColAdherenceLogs, patientKeys.keys)) {
        final data = doc.data();
        final localPatientId = patientKeys[_parentKey(data, 'patient')];
        final localMedicationId = medicationKeys[_parentKey(data, 'medication')];
        if (localPatientId == null || localMedicationId == null) continue;

        final result = await upsertLog(
          doc.id,
          data,
          localPatientId: localPatientId,
          localMedicationId: localMedicationId,
          localReminderId: reminderKeys[_parentKey(data, 'reminder')],
          allowInsert: true,
        );
        if (result != null && result.changed) {
          records++;
          touched.add(localPatientId);
        }
      }

      // The risk fields this device just pulled were computed by the patient's
      // own phone from whatever history it had. Now that the full history is
      // here, recompute them rather than triaging on someone else's numbers.
      await recalculateRiskFor(touched);

      final at = DateTime.now();
      await _saveClinicPullTime(workerId, at);
      debugPrint(
        '[Sync] Clinic pull for "$clinic" (worker $workerId): '
        '$patients patients, $records rows written.',
      );
      return ClinicPullSuccess(patients: patients, records: records, at: at);
    } catch (e) {
      debugPrint('[Sync] Clinic pull for "$clinic" failed: $e');
      return ClinicPullFailure(e.toString());
    }
  }

  /// When [workerId] last completed a clinic pull on this device, or null if
  /// they never have.
  Future<DateTime?> lastClinicPullAt(String workerId) async {
    final all = await _readClinicPullTimes();
    final raw = all[workerId];
    return raw is String ? DateTime.tryParse(raw) : null;
  }

  // ── Push queued deletions (local → Firestore) ──────────────────────────────

  /// Drains `pending_deletions`, removing each patient's Firestore documents.
  ///
  /// Entries are written by PatientMgmtRepository.deletePatient when the
  /// remote cleanup could not be done at the time — typically because the
  /// device was offline. Child documents are located by their `patientId`
  /// field, since the local rows that held their IDs are already gone.
  ///
  /// A failure on one entry is logged and skipped rather than thrown, so one
  /// stuck deletion cannot block the rest of the sync; it stays queued and is
  /// retried on the next online transition.
  Future<int> _pushDeletions() async {
    final fs = _firestore!;
    final queued = await _db.pendingDeletionsDao.getUnsynced();
    if (queued.isEmpty) return 0;

    int count = 0;

    for (final entry in queued) {
      try {
        final batch = fs.batch();

        batch.delete(
          fs.collection(kColPatients).doc(entry.patientId.toString()),
        );

        for (final col in [
          kColMedications,
          kColReminders,
          kColAdherenceLogs,
        ]) {
          final snap = await fs
              .collection(col)
              .where('patientId', isEqualTo: entry.patientId)
              .get();
          for (final doc in snap.docs) {
            batch.delete(doc.reference);
          }
        }

        final code = entry.activationCode;
        if (code != null && code.isNotEmpty) {
          batch.delete(fs.collection(kColActivationCodes).doc(code));
        }

        await batch.commit();
        await _db.pendingDeletionsDao.markAsSynced(entry.id);
        count++;
        debugPrint(
          '[Sync] Mirrored deletion of patient ${entry.patientId}.',
        );
      } catch (e) {
        debugPrint(
          '[Sync] Deletion of patient ${entry.patientId} still pending: $e',
        );
      }
    }

    return count;
  }

  // ── Push (local → Firestore) ───────────────────────────────────────────────

  Future<int> _push() async {
    int count = 0;
    final fs = _firestore!;

    // Patients (no pinHash)
    final patients = await _db.patientsDao.getUnsyncedPatients();
    for (final p in patients) {
      // A row pulled from another device already has a document; writing to
      // its own local id instead would fork the patient into two records.
      final docId = p.remoteId ?? p.id.toString();
      await fs.collection(kColPatients).doc(docId).set(
        {
          'localId': p.id,
          'registrationCode': p.registrationCode,
          'fullName': p.fullName,
          'phoneNumber': p.phoneNumber,
          'dateOfBirth': p.dateOfBirth,
          'gender': p.gender,
          'language': p.language,
          'caregiverPhone': p.caregiverPhone,
          if (p.clinicName != null) 'clinicName': p.clinicName,
          if (p.conditions != null) 'conditions': p.conditions,
          'riskLevel': p.riskLevel,
          'riskScore': p.riskScore,
          'adherencePercentage30Days': p.adherencePercentage30Days,
          'takenDoses30Days': p.takenDoses30Days,
          'missedDoses30Days': p.missedDoses30Days,
          'lastAdherenceLogAt': p.lastAdherenceLogAt != null
              ? Timestamp.fromDate(p.lastAdherenceLogAt!)
              : null,
          'createdAt': Timestamp.fromDate(p.createdAt),
          'updatedAt': Timestamp.fromDate(p.updatedAt),
        },
        SetOptions(merge: true),
      );
      debugPrint('[Sync] Risk summary synced to Firebase for patient ${p.id}.');
      if (p.remoteId == null) {
        await _db.patientsDao.setRemoteId(p.id, docId);
      }
      await _db.patientsDao.markAsSynced(p.id);
      count++;
    }

    // Medications
    final meds = await _db.medicationsDao.getUnsyncedMedications();
    for (final m in meds) {
      final docId = m.remoteId ?? m.id.toString();
      await fs.collection(kColMedications).doc(docId).set(
        {
          'localId': m.id,
          'patientId': m.patientId,
          // Stable parent reference — `patientId` above is only meaningful on
          // the device that created the row.
          'patientRemoteId': await _remotePatientId(m.patientId),
          'name': m.name,
          'dosage': m.dosage,
          'frequency': m.frequency,
          'customTimes': m.customTimes,
          'instructions': m.instructions,
          'startDate': m.startDate,
          'endDate': m.endDate,
          'isActive': m.isActive,
          'stockCount': m.stockCount,
          'refillReminderAt': m.refillReminderAt,
          'createdAt': Timestamp.fromDate(m.createdAt),
          'updatedAt': Timestamp.fromDate(m.updatedAt),
        },
        SetOptions(merge: true),
      );
      if (m.remoteId == null) {
        await _db.medicationsDao.setRemoteId(m.id, docId);
      }
      await _db.medicationsDao.markAsSynced(m.id);
      count++;
    }

    // Reminders
    final reminders = await _db.remindersDao.getUnsyncedReminders();
    for (final r in reminders) {
      final docId = r.remoteId ?? r.id.toString();
      await fs.collection(kColReminders).doc(docId).set(
        {
          'localId': r.id,
          'patientId': r.patientId,
          'patientRemoteId': await _remotePatientId(r.patientId),
          'medicationId': r.medicationId,
          'medicationRemoteId': await _remoteMedicationId(r.medicationId),
          'scheduledTime': r.scheduledTime,
          'graceMinutes': r.graceMinutes,
          'activeDays': r.activeDays,
          'deliveryChannel': r.deliveryChannel,
          'isActive': r.isActive,
          'snoozeDurationMinutes': r.snoozeDurationMinutes,
          'lastTriggeredAt': r.lastTriggeredAt != null
              ? Timestamp.fromDate(r.lastTriggeredAt!)
              : null,
          'createdAt': Timestamp.fromDate(r.createdAt),
          'updatedAt': Timestamp.fromDate(r.updatedAt),
        },
        SetOptions(merge: true),
      );
      if (r.remoteId == null) {
        await _db.remindersDao.setRemoteId(r.id, docId);
      }
      await _db.remindersDao.markAsSynced(r.id);
      count++;
    }

    // Adherence logs
    final logs = await _db.adherenceLogsDao.getUnsyncedLogs();
    for (final l in logs) {
      final docId = l.remoteId ?? l.id.toString();
      await fs.collection(kColAdherenceLogs).doc(docId).set(
        {
          'localId': l.id,
          'patientId': l.patientId,
          'patientRemoteId': await _remotePatientId(l.patientId),
          'medicationId': l.medicationId,
          'medicationRemoteId': await _remoteMedicationId(l.medicationId),
          'reminderId': l.reminderId,
          if (l.reminderId != null)
            'reminderRemoteId': await _remoteReminderId(l.reminderId!),
          'status': l.status,
          'scheduledAt': Timestamp.fromDate(l.scheduledAt),
          'takenAt': l.takenAt != null ? Timestamp.fromDate(l.takenAt!) : null,
          'minutesLate': l.minutesLate,
          'note': l.note,
          'isManualEntry': l.isManualEntry,
          'createdAt': Timestamp.fromDate(l.createdAt),
          'updatedAt': Timestamp.fromDate(l.updatedAt),
        },
        SetOptions(merge: true),
      );
      if (l.remoteId == null) {
        await _db.adherenceLogsDao.setRemoteId(l.id, docId);
      }
      await _db.adherenceLogsDao.markAsSynced(l.id);
      count++;
    }

    return count;
  }

  /// The document id a parent row is (or will be) stored under.
  Future<String> _remotePatientId(int localId) async {
    final row = await _db.patientsDao.getPatientById(localId);
    return row?.remoteId ?? localId.toString();
  }

  Future<String> _remoteMedicationId(int localId) async {
    final row = await _db.medicationsDao.getMedicationById(localId);
    return row?.remoteId ?? localId.toString();
  }

  Future<String> _remoteReminderId(int localId) async {
    final row = await _db.remindersDao.getReminderById(localId);
    return row?.remoteId ?? localId.toString();
  }

  // ── Pull (Firestore → local) ───────────────────────────────────────────────

  /// Incremental pull of everything that changed since the last sync.
  ///
  /// Covers all four synced tables. A worker editing a schedule writes
  /// medications and reminders, and that edit has to reach the other devices on
  /// an ordinary sync, not only on a full clinic pull.
  ///
  /// Patients are refreshed but never inserted here — a patient this device has
  /// never seen arrives through [pullClinicPatients], which knows which clinic
  /// to ask for. Child rows *are* inserted: a new medication for a patient
  /// already held is an edit to data this device owns a copy of.
  Future<int> _pull() async {
    final lastSync = await _getLastSyncTime();
    final since = Timestamp.fromDate(lastSync);

    int count = 0;
    count += await _pullPatients(since);
    // Medications before reminders and logs, which reference them.
    count += await _pullMedications(since);
    count += await _pullReminders(since);

    final touched = <int>{};
    count += await _pullLogs(since, touched: touched);
    await recalculateRiskFor(touched);

    return count;
  }

  /// Recomputes the risk summary for every patient whose dose history changed.
  ///
  /// The summary on a patient row is a cache of their logs, and the device
  /// that wrote it only saw the logs it had at the time. Once a pull brings
  /// down doses that device never saw, the cached `riskLevel`, `riskScore` and
  /// 30-day counters are stale — and the worker dashboard sorts and triages on
  /// exactly those fields, so it would be ranking patients on arithmetic done
  /// somewhere else against a shorter history. Recomputing locally is cheap and
  /// uses the same formula.
  @visibleForTesting
  Future<void> recalculateRiskFor(Set<int> patientIds) async {
    final recalculate = _recalculateRisk;
    if (recalculate == null || patientIds.isEmpty) return;

    int done = 0;
    for (final patientId in patientIds) {
      try {
        await recalculate(patientId);
        done++;
      } catch (e) {
        // One patient's arithmetic failing must not sink the whole sync.
        debugPrint('[Sync] Risk recalculation failed for $patientId: $e');
      }
    }
    debugPrint(
      '[Sync] Risk recalculated for $done of ${patientIds.length} patient(s) '
      'after pulling new dose logs.',
    );
  }

  Future<int> _pullPatients(Timestamp since) async {
    final snap = await _firestore!
        .collection(kColPatients)
        .where('updatedAt', isGreaterThan: since)
        .get();

    int count = 0;
    for (final doc in snap.docs) {
      final result =
          await upsertPatient(doc.id, doc.data(), allowInsert: false);
      if (result != null && result.changed) count++;
    }
    return count;
  }

  Future<int> _pullMedications(Timestamp since) async {
    final snap = await _firestore!
        .collection(kColMedications)
        .where('updatedAt', isGreaterThan: since)
        .get();

    int count = 0;
    for (final doc in snap.docs) {
      final data = doc.data();
      final localPatientId = await _localPatientIdFor(data);
      if (localPatientId == null) continue;

      final result = await upsertMedication(
        doc.id,
        data,
        localPatientId: localPatientId,
        allowInsert: true,
      );
      if (result != null && result.changed) count++;
    }
    return count;
  }

  Future<int> _pullReminders(Timestamp since) async {
    final snap = await _firestore!
        .collection(kColReminders)
        .where('updatedAt', isGreaterThan: since)
        .get();

    int count = 0;
    for (final doc in snap.docs) {
      final data = doc.data();
      final localPatientId = await _localPatientIdFor(data);
      final localMedicationId = await _localMedicationIdFor(data);
      if (localPatientId == null || localMedicationId == null) continue;

      final result = await upsertReminder(
        doc.id,
        data,
        localPatientId: localPatientId,
        localMedicationId: localMedicationId,
        allowInsert: true,
      );
      if (result != null && result.changed) count++;
    }
    return count;
  }

  /// Pulls changed dose logs, recording in [touched] every local patient whose
  /// history actually moved, so their risk summary can be recomputed after.
  Future<int> _pullLogs(Timestamp since, {required Set<int> touched}) async {
    final snap = await _firestore!
        .collection(kColAdherenceLogs)
        .where('updatedAt', isGreaterThan: since)
        .get();

    int count = 0;
    for (final doc in snap.docs) {
      final data = doc.data();
      final localPatientId = await _localPatientIdFor(data);
      final localMedicationId = await _localMedicationIdFor(data);
      if (localPatientId == null || localMedicationId == null) continue;

      final result = await upsertLog(
        doc.id,
        data,
        localPatientId: localPatientId,
        localMedicationId: localMedicationId,
        localReminderId: await _localReminderIdFor(data),
        allowInsert: true,
      );
      if (result != null && result.changed) {
        count++;
        touched.add(localPatientId);
      }
    }
    return count;
  }

  // ── Upserts ────────────────────────────────────────────────────────────────

  /// Applies one patient document.
  ///
  /// Returns null when the document was skipped entirely — either it could not
  /// be matched and [allowInsert] is false, or it carries too little to insert.
  /// A `changed: false` result means the row was found but left alone, which is
  /// what happens when the local copy has unsent changes.
  ///
  /// `pinHash` is never read from the document. A patient's hash reaches their
  /// own device through the activation flow; no other device needs it.
  @visibleForTesting
  Future<UpsertOutcome?> upsertPatient(
    String docId,
    Map<String, dynamic> data, {
    required bool allowInsert,
  }) async {
    final dao = _db.patientsDao;
    final remoteUpdatedAt = _dateOf(data['updatedAt']) ?? DateTime.now();
    final registrationCode = data['registrationCode'] as String?;

    var local = await dao.getPatientByRemoteId(docId);
    // Pre-v8 rows carry no remote id. The registration code is assigned by the
    // clinic and already treated as unique, so it identifies the same person.
    if (local == null &&
        registrationCode != null &&
        registrationCode.isNotEmpty) {
      local = await dao.getPatientByRegistrationCode(registrationCode);
    }

    if (local != null) {
      if (local.remoteId == null) await dao.setRemoteId(local.id, docId);

      if (!ConflictResolver.remoteWins(
        localUpdatedAt: local.updatedAt,
        remoteUpdatedAt: remoteUpdatedAt,
        localIsSynced: local.isSynced,
      )) {
        return (localId: local.id, changed: false);
      }

      // Fields absent from the document are left untouched rather than
      // nulled: documents written by different generations of the push carry
      // different subsets, and a missing field means "no news", not "cleared".
      await dao.updatePatientFields(
        local.id,
        PatientsCompanion(
          fullName: Value.absentIfNull(data['fullName'] as String?),
          riskLevel: Value.absentIfNull(data['riskLevel'] as String?),
          riskScore: Value.absentIfNull(data['riskScore'] as int?),
          adherencePercentage30Days: Value.absentIfNull(
              (data['adherencePercentage30Days'] as num?)?.toDouble()),
          takenDoses30Days:
              Value.absentIfNull(data['takenDoses30Days'] as int?),
          missedDoses30Days:
              Value.absentIfNull(data['missedDoses30Days'] as int?),
          lastAdherenceLogAt:
              Value.absentIfNull(_dateOf(data['lastAdherenceLogAt'])),
          caregiverPhone: Value.absentIfNull(data['caregiverPhone'] as String?),
          clinicName: Value.absentIfNull(data['clinicName'] as String?),
          conditions: Value.absentIfNull(data['conditions'] as String?),
          language: Value.absentIfNull(data['language'] as String?),
          activationCode: Value.absentIfNull(data['activationCode'] as String?),
          isActivated: Value.absentIfNull(data['isActivated'] as bool?),
          activatedAt: Value.absentIfNull(_dateOf(data['activatedAt'])),
          updatedAt: Value(remoteUpdatedAt),
          isSynced: const Value(true),
        ),
      );
      return (localId: local.id, changed: true);
    }

    if (!allowInsert || registrationCode == null || registrationCode.isEmpty) {
      return null;
    }

    final localId = await dao.insertPatient(
      PatientsCompanion(
        remoteId: Value(docId),
        registrationCode: Value(registrationCode),
        fullName: Value(data['fullName'] as String? ?? registrationCode),
        phoneNumber: Value(data['phoneNumber'] as String? ?? ''),
        dateOfBirth: Value(data['dateOfBirth'] as String? ?? ''),
        // 'gender' has a minimum length, so it cannot be left blank.
        gender: Value(data['gender'] as String? ?? 'other'),
        // Never pulled — see the note on this method.
        pinHash: const Value(''),
        language: Value(data['language'] as String? ?? 'en'),
        caregiverPhone: Value(data['caregiverPhone'] as String?),
        clinicName: Value(data['clinicName'] as String?),
        conditions: Value(data['conditions'] as String?),
        activationCode: Value(data['activationCode'] as String?),
        isActivated: Value(data['isActivated'] as bool? ?? false),
        activatedAt: Value(_dateOf(data['activatedAt'])),
        riskLevel: Value(data['riskLevel'] as String? ?? kRiskLow),
        riskScore: Value(data['riskScore'] as int?),
        adherencePercentage30Days:
            Value((data['adherencePercentage30Days'] as num?)?.toDouble()),
        takenDoses30Days: Value(data['takenDoses30Days'] as int?),
        missedDoses30Days: Value(data['missedDoses30Days'] as int?),
        lastAdherenceLogAt: Value(_dateOf(data['lastAdherenceLogAt'])),
        createdAt: Value(_dateOf(data['createdAt']) ?? remoteUpdatedAt),
        updatedAt: Value(remoteUpdatedAt),
        isSynced: const Value(true),
      ),
    );
    return (localId: localId, changed: true);
  }

  @visibleForTesting
  Future<UpsertOutcome?> upsertMedication(
    String docId,
    Map<String, dynamic> data, {
    required int localPatientId,
    required bool allowInsert,
  }) async {
    final dao = _db.medicationsDao;
    final remoteUpdatedAt = _dateOf(data['updatedAt']) ?? DateTime.now();
    final name = data['name'] as String?;
    final startDate = data['startDate'] as String?;

    var local = await dao.getMedicationByRemoteId(docId);
    // Pre-v8 rows: the same drug from the same start date is the same
    // prescription.
    if (local == null && name != null) {
      final existing = await dao.getMedicationsForPatient(localPatientId);
      for (final m in existing) {
        if (m.remoteId == null &&
            m.name.toLowerCase() == name.toLowerCase() &&
            m.startDate == (startDate ?? m.startDate)) {
          local = m;
          break;
        }
      }
    }

    if (local != null) {
      if (local.remoteId == null) await dao.setRemoteId(local.id, docId);

      if (!ConflictResolver.remoteWins(
        localUpdatedAt: local.updatedAt,
        remoteUpdatedAt: remoteUpdatedAt,
        localIsSynced: local.isSynced,
      )) {
        return (localId: local.id, changed: false);
      }

      await dao.updateMedicationFields(
        local.id,
        MedicationsCompanion(
          name: Value.absentIfNull(name),
          dosage: Value.absentIfNull(data['dosage'] as String?),
          frequency: Value.absentIfNull(data['frequency'] as String?),
          customTimes: Value.absentIfNull(data['customTimes'] as String?),
          instructions: Value.absentIfNull(data['instructions'] as String?),
          startDate: Value.absentIfNull(startDate),
          endDate: Value.absentIfNull(data['endDate'] as String?),
          isActive: Value.absentIfNull(data['isActive'] as bool?),
          stockCount: Value.absentIfNull(data['stockCount'] as int?),
          refillReminderAt:
              Value.absentIfNull(data['refillReminderAt'] as int?),
          updatedAt: Value(remoteUpdatedAt),
          isSynced: const Value(true),
        ),
      );
      return (localId: local.id, changed: true);
    }

    if (!allowInsert || name == null || name.isEmpty) return null;

    final localId = await dao.insertMedication(
      MedicationsCompanion(
        remoteId: Value(docId),
        patientId: Value(localPatientId),
        name: Value(name),
        // 'dosage' has a minimum length, so it cannot be left blank.
        dosage: Value(_orDash(data['dosage'] as String?)),
        frequency: Value(data['frequency'] as String? ?? 'daily'),
        customTimes: Value(data['customTimes'] as String?),
        instructions: Value(data['instructions'] as String?),
        // A medication with no start date would be treated as prescribed on
        // every day of the lookback, so fall back to when it was created.
        startDate: Value(
          startDate ??
              (_dateOf(data['createdAt']) ?? remoteUpdatedAt)
                  .toIso8601String()
                  .substring(0, 10),
        ),
        endDate: Value(data['endDate'] as String?),
        isActive: Value(data['isActive'] as bool? ?? true),
        stockCount: Value(data['stockCount'] as int?),
        refillReminderAt: Value(data['refillReminderAt'] as int?),
        createdAt: Value(_dateOf(data['createdAt']) ?? remoteUpdatedAt),
        updatedAt: Value(remoteUpdatedAt),
        isSynced: const Value(true),
      ),
    );
    return (localId: localId, changed: true);
  }

  @visibleForTesting
  Future<UpsertOutcome?> upsertReminder(
    String docId,
    Map<String, dynamic> data, {
    required int localPatientId,
    required int localMedicationId,
    required bool allowInsert,
  }) async {
    final dao = _db.remindersDao;
    final remoteUpdatedAt = _dateOf(data['updatedAt']) ?? DateTime.now();
    final scheduledTime = data['scheduledTime'] as String?;

    var local = await dao.getReminderByRemoteId(docId);
    // Pre-v8 rows: one slot per medication per time of day.
    if (local == null && scheduledTime != null) {
      final existing = await dao.getRemindersForPatient(localPatientId);
      for (final r in existing) {
        if (r.remoteId == null &&
            r.medicationId == localMedicationId &&
            r.scheduledTime == scheduledTime) {
          local = r;
          break;
        }
      }
    }

    if (local != null) {
      if (local.remoteId == null) await dao.setRemoteId(local.id, docId);

      if (!ConflictResolver.remoteWins(
        localUpdatedAt: local.updatedAt,
        remoteUpdatedAt: remoteUpdatedAt,
        localIsSynced: local.isSynced,
      )) {
        return (localId: local.id, changed: false);
      }

      await dao.updateReminderFields(
        local.id,
        RemindersCompanion(
          // The time itself can move — that is the schedule edit this pull
          // exists to deliver. The notification id is left alone: it belongs to
          // whichever device scheduled the local notification.
          scheduledTime: Value.absentIfNull(scheduledTime),
          graceMinutes: Value.absentIfNull(data['graceMinutes'] as int?),
          activeDays: Value.absentIfNull(data['activeDays'] as String?),
          deliveryChannel:
              Value.absentIfNull(data['deliveryChannel'] as String?),
          isActive: Value.absentIfNull(data['isActive'] as bool?),
          snoozeDurationMinutes:
              Value.absentIfNull(data['snoozeDurationMinutes'] as int?),
          lastTriggeredAt: Value.absentIfNull(_dateOf(data['lastTriggeredAt'])),
          updatedAt: Value(remoteUpdatedAt),
          isSynced: const Value(true),
        ),
      );
      return (localId: local.id, changed: true);
    }

    if (!allowInsert || scheduledTime == null || scheduledTime.isEmpty) {
      return null;
    }

    final localId = await dao.insertReminder(
      RemindersCompanion(
        remoteId: Value(docId),
        patientId: Value(localPatientId),
        medicationId: Value(localMedicationId),
        scheduledTime: Value(scheduledTime),
        graceMinutes:
            Value(data['graceMinutes'] as int? ?? kDefaultGraceMinutes),
        activeDays: Value(data['activeDays'] as String?),
        deliveryChannel: Value(data['deliveryChannel'] as String? ?? 'push'),
        isActive: Value(data['isActive'] as bool? ?? true),
        snoozeDurationMinutes: Value(data['snoozeDurationMinutes'] as int? ?? 0),
        lastTriggeredAt: Value(_dateOf(data['lastTriggeredAt'])),
        createdAt: Value(_dateOf(data['createdAt']) ?? remoteUpdatedAt),
        updatedAt: Value(remoteUpdatedAt),
        isSynced: const Value(true),
      ),
    );
    return (localId: localId, changed: true);
  }

  @visibleForTesting
  Future<UpsertOutcome?> upsertLog(
    String docId,
    Map<String, dynamic> data, {
    required int localPatientId,
    required int localMedicationId,
    int? localReminderId,
    required bool allowInsert,
  }) async {
    final dao = _db.adherenceLogsDao;
    final remoteUpdatedAt = _dateOf(data['updatedAt']) ?? DateTime.now();
    final scheduledAt = _dateOf(data['scheduledAt']);
    final status = data['status'] as String?;

    var local = await dao.getLogByRemoteId(docId);
    // Pre-v8 rows: the table's own unique key is (patient, medication, slot).
    if (local == null && scheduledAt != null) {
      local = await dao.getLogForScheduledDose(
        patientId: localPatientId,
        medicationId: localMedicationId,
        scheduledAt: scheduledAt,
      );
    }

    if (local != null) {
      if (local.remoteId == null) await dao.setRemoteId(local.id, docId);

      if (!ConflictResolver.remoteWins(
        localUpdatedAt: local.updatedAt,
        remoteUpdatedAt: remoteUpdatedAt,
        localIsSynced: local.isSynced,
      )) {
        return (localId: local.id, changed: false);
      }

      await dao.updateLogFields(
        local.id,
        AdherenceLogsCompanion(
          status: Value.absentIfNull(status),
          takenAt: Value.absentIfNull(_dateOf(data['takenAt'])),
          minutesLate: Value.absentIfNull(data['minutesLate'] as int?),
          note: Value.absentIfNull(data['note'] as String?),
          updatedAt: Value(remoteUpdatedAt),
          isSynced: const Value(true),
        ),
      );
      return (localId: local.id, changed: true);
    }

    if (!allowInsert || status == null || scheduledAt == null) return null;

    final localId = await dao.insertLog(
      AdherenceLogsCompanion(
        remoteId: Value(docId),
        patientId: Value(localPatientId),
        medicationId: Value(localMedicationId),
        reminderId: Value(localReminderId),
        status: Value(status),
        scheduledAt: Value(scheduledAt),
        takenAt: Value(_dateOf(data['takenAt'])),
        minutesLate: Value(data['minutesLate'] as int?),
        note: Value(data['note'] as String?),
        isManualEntry: Value(data['isManualEntry'] as bool? ?? false),
        createdAt: Value(_dateOf(data['createdAt']) ?? remoteUpdatedAt),
        updatedAt: Value(remoteUpdatedAt),
        isSynced: const Value(true),
      ),
    );
    // insertLog uses insertOrIgnore, so a row that lost a race on the unique
    // key reports no insert.
    return localId == 0 ? null : (localId: localId, changed: true);
  }

  // ── Document → local row resolution ────────────────────────────────────────

  /// The key a child document uses to name its parent.
  ///
  /// Prefers the remote id written by [_push]; falls back to the originating
  /// device's local id, which is what documents written before `remoteId`
  /// existed carry — and which equals the parent's document id, since that is
  /// how those rows were pushed.
  static String? _parentKey(Map<String, dynamic> data, String parent) {
    final remote = data['${parent}RemoteId'];
    if (remote is String && remote.isNotEmpty) return remote;
    return data['${parent}Id']?.toString();
  }

  Future<int?> _localPatientIdFor(Map<String, dynamic> data) async {
    final key = _parentKey(data, 'patient');
    if (key == null) return null;

    final byRemote = await _db.patientsDao.getPatientByRemoteId(key);
    if (byRemote != null) return byRemote.id;

    // Legacy: the parent was pushed from this device before remote ids
    // existed, so its local id is still the document id. Only trusted when the
    // local row has no remote id of its own — a row that has one belongs to
    // some other document.
    final legacyId = int.tryParse(key);
    if (legacyId == null) return null;
    final candidate = await _db.patientsDao.getPatientById(legacyId);
    return (candidate != null && candidate.remoteId == null)
        ? candidate.id
        : null;
  }

  Future<int?> _localMedicationIdFor(Map<String, dynamic> data) async {
    final key = _parentKey(data, 'medication');
    if (key == null) return null;

    final byRemote = await _db.medicationsDao.getMedicationByRemoteId(key);
    if (byRemote != null) return byRemote.id;

    final legacyId = int.tryParse(key);
    if (legacyId == null) return null;
    final candidate = await _db.medicationsDao.getMedicationById(legacyId);
    return (candidate != null && candidate.remoteId == null)
        ? candidate.id
        : null;
  }

  Future<int?> _localReminderIdFor(Map<String, dynamic> data) async {
    final key = _parentKey(data, 'reminder');
    if (key == null) return null;

    final byRemote = await _db.remindersDao.getReminderByRemoteId(key);
    if (byRemote != null) return byRemote.id;

    final legacyId = int.tryParse(key);
    if (legacyId == null) return null;
    final candidate = await _db.remindersDao.getReminderById(legacyId);
    return (candidate != null && candidate.remoteId == null)
        ? candidate.id
        : null;
  }

  /// Every document in [collection] belonging to any of [parentKeys].
  ///
  /// Queries both the remote-id field and the legacy local-id field, since a
  /// clinic's documents may have been written by either generation of [_push],
  /// and merges the two by document id. `whereIn` is chunked — see
  /// [_kWhereInChunk].
  Future<List<QueryDocumentSnapshot<Map<String, dynamic>>>> _childDocs(
    String collection,
    Iterable<String> parentKeys,
  ) async {
    final fs = _firestore!;
    final keys = parentKeys.toSet().toList();
    final legacyKeys = keys.map(int.tryParse).whereType<int>().toList();

    final merged = <String, QueryDocumentSnapshot<Map<String, dynamic>>>{};

    for (final chunk in _chunk(keys)) {
      final snap = await fs
          .collection(collection)
          .where('patientRemoteId', whereIn: chunk)
          .get();
      for (final doc in snap.docs) {
        merged[doc.id] = doc;
      }
    }

    for (final chunk in _chunk(legacyKeys)) {
      final snap = await fs
          .collection(collection)
          .where('patientId', whereIn: chunk)
          .get();
      for (final doc in snap.docs) {
        merged.putIfAbsent(doc.id, () => doc);
      }
    }

    return merged.values.toList();
  }

  static Iterable<List<T>> _chunk<T>(List<T> items) sync* {
    for (var i = 0; i < items.length; i += _kWhereInChunk) {
      final end =
          i + _kWhereInChunk > items.length ? items.length : i + _kWhereInChunk;
      yield items.sublist(i, end);
    }
  }

  /// Firestore hands back a [Timestamp]; a document written moments ago by
  /// another client can still have a null server timestamp.
  static DateTime? _dateOf(Object? value) =>
      value is Timestamp ? value.toDate() : null;

  static String _orDash(String? value) =>
      (value == null || value.isEmpty) ? '-' : value;

  // ── Last sync timestamp persistence ───────────────────────────────────────

  static const _syncFileName = 'last_sync.json';
  static const _clinicPullFileName = 'last_clinic_pull.json';

  Future<DateTime> _getLastSyncTime() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}/$_syncFileName');
      if (!file.existsSync()) return DateTime(2000);
      final raw = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      return DateTime.parse(raw['lastSync'] as String);
    } catch (_) {
      return DateTime(2000);
    }
  }

  Future<void> _saveLastSyncTime(DateTime dt) async {
    final dir = await getApplicationDocumentsDirectory();
    final file = File('${dir.path}/$_syncFileName');
    file.writeAsStringSync(jsonEncode({'lastSync': dt.toIso8601String()}));
  }

  /// Clinic pull times are kept per worker, so two workers sharing a device
  /// each see when their own clinic was last fetched.
  Future<Map<String, dynamic>> _readClinicPullTimes() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}/$_clinicPullFileName');
      if (!file.existsSync()) return {};
      return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveClinicPullTime(String workerId, DateTime dt) async {
    try {
      final all = await _readClinicPullTimes();
      all[workerId] = dt.toIso8601String();
      final dir = await getApplicationDocumentsDirectory();
      File('${dir.path}/$_clinicPullFileName')
          .writeAsStringSync(jsonEncode(all));
    } catch (e) {
      // A missing timestamp only costs the UI its "last synced" line.
      debugPrint('[Sync] Could not record clinic pull time: $e');
    }
  }
}
