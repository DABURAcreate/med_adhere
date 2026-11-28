import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';

import '../../../core/database/app_database.dart';
import '../../../core/sync/sync_service.dart';
import '../../../core/utils/constants.dart';
import '../../risk_assessment/domain/risk_engine.dart';
import '../../risk_assessment/domain/risk_model.dart';
import '../domain/today_dose_item.dart';

/// Wraps AdherenceLogsDao with business-level operations.
/// All dose-logging flows go through here so the risk engine is always
/// re-evaluated after a state change.
class AdherenceRepository {
  final AppDatabase _db;
  final RiskEngine _riskEngine;
  final SyncService? _sync;

  /// [sync] is optional so the repository can be built without a backend — in
  /// tests, and in any build where Firebase is absent. When it is missing,
  /// logged doses simply stay `isSynced = false` for the next cycle to collect.
  const AdherenceRepository({
    required AppDatabase db,
    required RiskEngine riskEngine,
    SyncService? sync,
  })  : _db = db,
        _riskEngine = riskEngine,
        _sync = sync;

  /// Pushes a freshly logged dose without making the caller wait for it.
  ///
  /// A dose log is the one piece of data the worker's dashboard genuinely
  /// cannot be late with, and waiting for a connectivity flip meant a phone
  /// that never went offline never sent anything at all.
  ///
  /// Deliberately not awaited: tapping "Taken" must not block on the network.
  /// [SyncService.sync] returns rather than throws, and no-ops when offline or
  /// unconfigured, so there is nothing to handle here — the row keeps
  /// `isSynced = false` and the existing queue carries it.
  void _pushInBackground() {
    final sync = _sync;
    if (sync == null) return;
    unawaited(sync.sync());
  }

  // ── Today dose stream ─────────────────────────────────────────────────────

  /// Returns a live stream of today's dose slots for the home screen.
  ///
  /// Produces one [TodayDoseItem] per active reminder (dose time slot).
  /// When a medication has no reminders, one fallback item is produced with
  /// scheduledAt = dayStart.
  ///
  /// The stream re-emits whenever an adherence log changes today. Each
  /// emission re-fetches medications and reminders to pick up schedule changes.
  Stream<List<TodayDoseItem>> watchTodayDoses(int patientId) async* {
    final today = DateTime.now();
    final dayStart = DateTime(today.year, today.month, today.day);
    final dayEnd = dayStart.add(const Duration(days: 1));

    await for (final logs in _db.adherenceLogsDao.watchLogsInRange(
      patientId: patientId,
      from: dayStart,
      to: dayEnd,
    )) {
      final meds =
          await _db.medicationsDao.getActiveMedicationsForPatient(patientId);
      final reminders =
          await _db.remindersDao.getActiveRemindersForPatient(patientId);

      // Group reminders by medicationId
      final remindersByMed = <int, List<Reminder>>{};
      for (final r in reminders) {
        remindersByMed.putIfAbsent(r.medicationId, () => []).add(r);
      }

      // Build log lookup keyed by "medicationId_scheduledAtMs"
      final logByKey = <String, AdherenceLog>{};
      for (final l in logs) {
        final key = '${l.medicationId}_${l.scheduledAt.millisecondsSinceEpoch}';
        logByKey[key] = l;
      }

      final items = <TodayDoseItem>[];

      for (final med in meds) {
        // Keep today's list in step with the auto-mark pass: a course that
        // has not started, or has already ended, contributes no dose today.
        if (!_isPrescribedOn(med, dayStart)) continue;

        final medReminders = remindersByMed[med.id] ?? [];

        if (medReminders.isEmpty) {
          // Fallback: one card per medication scheduled at midnight
          final scheduledAt = dayStart;
          final key = '${med.id}_${scheduledAt.millisecondsSinceEpoch}';
          final log = logByKey[key];
          items.add(TodayDoseItem(
            patientId: patientId,
            medicationId: med.id,
            medicationName: med.name,
            doseTime: '--:--',
            reminderId: null,
            status: _resolveStatus(
              log: log,
              scheduledAt: scheduledAt,
              graceMinutes: kDefaultGraceMinutes,
            ),
            scheduledAt: scheduledAt,
            graceMinutes: kDefaultGraceMinutes,
            loggedAt: log?.takenAt ?? log?.updatedAt,
            logId: log?.id,
          ));
        } else {
          for (final r in medReminders) {
            final scheduledAt = _slotFor(dayStart, r.scheduledTime);
            final key = '${med.id}_${scheduledAt.millisecondsSinceEpoch}';
            final log = logByKey[key];
            items.add(TodayDoseItem(
              patientId: patientId,
              medicationId: med.id,
              medicationName: med.name,
              doseTime: r.scheduledTime,
              reminderId: r.id,
              status: _resolveStatus(
                log: log,
                scheduledAt: scheduledAt,
                graceMinutes: r.graceMinutes,
              ),
              scheduledAt: scheduledAt,
              graceMinutes: r.graceMinutes,
              loggedAt: log?.takenAt ?? log?.updatedAt,
              logId: log?.id,
            ));
          }
        }
      }

      // Sort by scheduled time so the next upcoming dose appears first
      items.sort((a, b) => a.scheduledAt.compareTo(b.scheduledAt));

      debugPrint(
        '[Adherence] watchTodayDoses emitting ${items.length} items'
        ' (taken=${items.where((i) => i.status == DoseStatus.taken).length}'
        ', late=${items.where((i) => i.status == DoseStatus.late).length}'
        ', skipped=${items.where((i) => i.status == DoseStatus.skipped).length}'
        ', missed=${items.where((i) => i.status == DoseStatus.missed).length}'
        ', pending=${items.where((i) => i.status == DoseStatus.pending).length})',
      );
      yield items;
    }
  }

  /// Builds the exact DateTime for an "HH:mm" slot on [day].
  static DateTime _slotFor(DateTime day, String scheduledTime) {
    final parts = scheduledTime.split(':');
    final hour = int.tryParse(parts[0]) ?? 0;
    final minute = parts.length > 1 ? (int.tryParse(parts[1]) ?? 0) : 0;
    return DateTime(day.year, day.month, day.day, hour, minute);
  }

  /// Whether [med] was actually prescribed on [day].
  ///
  /// `isActive` alone says nothing about *when* a course runs, so without this
  /// a dose slot gets invented for every day in the lookback window —
  /// including days before the patient was put on the medication. Those
  /// phantom slots would then be auto-marked missed and would drag the risk
  /// score down for a course that had not started.
  ///
  /// Dates are stored as ISO `yyyy-MM-dd`; an unparseable or absent
  /// startDate is treated as "always on", matching the lenient behaviour of
  /// the rest of the schedule code.
  static bool _isPrescribedOn(Medication med, DateTime day) {
    final dayDate = DateTime(day.year, day.month, day.day);

    final start = DateTime.tryParse(med.startDate);
    if (start != null) {
      final startDate = DateTime(start.year, start.month, start.day);
      if (dayDate.isBefore(startDate)) return false;
    }

    final endRaw = med.endDate;
    if (endRaw != null && endRaw.isNotEmpty) {
      final end = DateTime.tryParse(endRaw);
      if (end != null) {
        final endDate = DateTime(end.year, end.month, end.day);
        if (dayDate.isAfter(endDate)) return false;
      }
    }

    return true;
  }

  /// Resolves the card status for one slot.
  ///
  /// An unlogged slot whose window has already shut reads as
  /// [DoseStatus.missed] straight away, rather than sitting on a stale
  /// pending card until the next auto-mark pass writes the row. The pass
  /// follows within [kDoseWindowCheckInterval] and agrees with what was
  /// already on screen, so the card does not change under the patient.
  static DoseStatus _resolveStatus({
    required AdherenceLog? log,
    required DateTime scheduledAt,
    required int graceMinutes,
  }) {
    if (log == null) {
      final windowEnd = scheduledAt.add(Duration(minutes: graceMinutes));
      return DateTime.now().isAfter(windowEnd)
          ? DoseStatus.missed
          : DoseStatus.pending;
    }
    return switch (log.status) {
      kStatusTaken => DoseStatus.taken,
      kStatusLate => DoseStatus.late,
      kStatusSkipped => DoseStatus.skipped,
      kStatusMissed => DoseStatus.missed,
      _ => DoseStatus.pending,
    };
  }

  // ── Home-screen dose actions ──────────────────────────────────────────────

  /// Marks a specific dose slot as taken.
  ///
  /// Records [kStatusTaken] when the dose is logged inside its window and
  /// [kStatusLate] once the window has shut, with the overshoot stored in
  /// `minutesLate`. The risk engine counts both as adherent; the distinction
  /// is kept for reports.
  ///
  /// Checks whether the exact slot (patientId + medicationId + scheduledAt)
  /// already has a log. If it does, this is a no-op — the card is already
  /// locked. Otherwise inserts a new log, decrements stock, and recalculates
  /// patient risk.
  Future<void> markDoseTaken({
    required int patientId,
    required int medicationId,
    required DateTime scheduledAt,
    int? reminderId,
    int graceMinutes = kDefaultGraceMinutes,
  }) async {
    final existing = await _db.adherenceLogsDao.getLogForScheduledDose(
      patientId: patientId,
      medicationId: medicationId,
      scheduledAt: scheduledAt,
    );
    if (existing != null) {
      debugPrint(
        '[Adherence] markDoseTaken: slot already logged (id=${existing.id}), skipping',
      );
      return;
    }

    final now = DateTime.now();
    final windowEnd = scheduledAt.add(Duration(minutes: graceMinutes));
    final isLate = now.isAfter(windowEnd);
    final status = isLate ? kStatusLate : kStatusTaken;

    debugPrint(
      '[Adherence] markDoseTaken: inserting $status log for med=$medicationId'
      ' at $scheduledAt (window closed $windowEnd)',
    );
    await _db.adherenceLogsDao.insertLog(
      AdherenceLogsCompanion(
        patientId: Value(patientId),
        medicationId: Value(medicationId),
        reminderId: Value(reminderId),
        status: Value(status),
        scheduledAt: Value(scheduledAt),
        takenAt: Value(now),
        minutesLate: Value(
          isLate ? now.difference(scheduledAt).inMinutes : null,
        ),
        isManualEntry: const Value(true),
        isSynced: const Value(false),
      ),
    );
    await _db.medicationsDao.decrementStock(medicationId);
    await _riskEngine.calculate(patientId);
    _pushInBackground();
  }

  /// Marks a specific dose slot as skipped — a deliberate patient decision,
  /// which the risk engine excludes from the adherence denominator.
  ///
  /// Same guard as [markDoseTaken] — already-logged slots are left alone.
  ///
  /// There is deliberately no manual counterpart for 'missed': a miss is only
  /// ever recorded by [autoMarkPastDoses], once a dose window has closed with
  /// nothing logged against it.
  Future<void> markDoseSkipped({
    required int patientId,
    required int medicationId,
    required DateTime scheduledAt,
    int? reminderId,
    String? note,
  }) async {
    final existing = await _db.adherenceLogsDao.getLogForScheduledDose(
      patientId: patientId,
      medicationId: medicationId,
      scheduledAt: scheduledAt,
    );
    if (existing != null) {
      debugPrint(
        '[Adherence] markDoseSkipped: slot already logged (id=${existing.id}), skipping',
      );
      return;
    }

    debugPrint(
      '[Adherence] markDoseSkipped: inserting log for med=$medicationId at $scheduledAt',
    );
    await _db.adherenceLogsDao.insertLog(
      AdherenceLogsCompanion(
        patientId: Value(patientId),
        medicationId: Value(medicationId),
        reminderId: Value(reminderId),
        status: const Value(kStatusSkipped),
        scheduledAt: Value(scheduledAt),
        note: Value(note),
        isManualEntry: const Value(true),
        isSynced: const Value(false),
      ),
    );
    await _riskEngine.calculate(patientId);
    _pushInBackground();
  }

  // ── Queries ────────────────────────────────────────────────────────────────

  Future<List<AdherenceLog>> getLogsForPatient(int patientId) =>
      _db.adherenceLogsDao.getLogsForPatient(patientId);

  Stream<List<AdherenceLog>> watchLogsForPatient(int patientId) =>
      _db.adherenceLogsDao.watchLogsForPatient(patientId);

  Future<List<AdherenceLog>> getLogsInRange({
    required int patientId,
    required DateTime from,
    required DateTime to,
  }) =>
      _db.adherenceLogsDao
          .getLogsInRange(patientId: patientId, from: from, to: to);

  Stream<List<AdherenceLog>> watchLogsInRange({
    required int patientId,
    required DateTime from,
    required DateTime to,
  }) =>
      _db.adherenceLogsDao
          .watchLogsInRange(patientId: patientId, from: from, to: to);

  Future<List<AdherenceLog>> getLogsForDay({
    required int patientId,
    required DateTime day,
  }) =>
      _db.adherenceLogsDao.getLogsForDay(patientId: patientId, day: day);

  Future<int> getCurrentStreak(int patientId) =>
      _db.adherenceLogsDao.getCurrentStreak(patientId);

  // ── Dose logging ───────────────────────────────────────────────────────────

  /// Records a new dose event with the given [status].
  /// Re-calculates risk after the insert and returns the updated [RiskResult].
  ///
  /// Low-level primitive — prefer [markDoseTaken] / [markDoseSkipped] from the
  /// UI, as they resolve taken-vs-late from the dose window. Do not pass
  /// [kStatusMissed] here from a patient-facing path; misses belong to
  /// [autoMarkPastDoses].
  Future<RiskResult> logDose({
    required int patientId,
    required int medicationId,
    required DateTime scheduledAt,
    required String status,
    int? reminderId,
    String? note,
    bool isManualEntry = false,
  }) async {
    final now = DateTime.now();
    final minutesLate = status == kStatusLate
        ? now.difference(scheduledAt).inMinutes.abs()
        : null;

    await _db.adherenceLogsDao.insertLog(
      AdherenceLogsCompanion(
        patientId: Value(patientId),
        medicationId: Value(medicationId),
        reminderId: Value(reminderId),
        status: Value(status),
        scheduledAt: Value(scheduledAt),
        takenAt: Value(
          status == kStatusTaken || status == kStatusLate ? now : null,
        ),
        minutesLate: Value(minutesLate),
        note: Value(note),
        isManualEntry: Value(isManualEntry),
      ),
    );

    if (status == kStatusTaken || status == kStatusLate) {
      await _db.medicationsDao.decrementStock(medicationId);
    }

    final result = await _riskEngine.calculate(patientId);
    _pushInBackground();
    return result;
  }

  Future<RiskResult> markTaken(int logId, int patientId,
      {DateTime? takenAt}) async {
    await _db.adherenceLogsDao.markAsTaken(logId, takenAt: takenAt);
    final result = await _riskEngine.calculate(patientId);
    _pushInBackground();
    return result;
  }

  Future<RiskResult> markSkipped(int logId, int patientId,
      {String? note}) async {
    await _db.adherenceLogsDao.markAsSkipped(logId, note: note);
    final result = await _riskEngine.calculate(patientId);
    _pushInBackground();
    return result;
  }

  // There is no markMissed counterpart on purpose. A miss is not a patient
  // action — it is the absence of one, recorded by [autoMarkPastDoses] once
  // the dose window has closed.

  // ── Auto-mark missed ──────────────────────────────────────────────────────

  /// Scans the last [lookbackDays] days for dose slots that were never logged
  /// and inserts a 'missed' record for every one whose window has closed.
  ///
  /// This is the *only* path that records a miss. A slot is marked missed when
  /// both hold:
  ///   - now is past `scheduledAt + graceMinutes` for that reminder, and
  ///   - no log exists for (patientId, medicationId, scheduledAt).
  ///
  /// Each reminder contributes its own `graceMinutes`, so a dose with a
  /// generous window is not marked missed on the same clock as a tight one.
  /// Medications with no reminder row use [kDefaultGraceMinutes] against
  /// their midnight fallback slot.
  ///
  /// Inserts go through `insertOrIgnore` on the
  /// (patientId, medicationId, scheduledAt) unique key, so a replay — or two
  /// passes racing on the same slot — cannot duplicate a row.
  ///
  /// Called at startup, after login, when the home screen loads, and on a
  /// periodic timer by [DoseWindowMonitor] so a window closing mid-session is
  /// caught without a restart. Re-runs the risk engine whenever it writes
  /// anything, keeping `riskLevel` and `riskScore` on the patient row correct.
  ///
  /// Returns the number of auto-inserted logs.
  Future<int> autoMarkPastDoses(
    int patientId, {
    int lookbackDays = 7,
  }) async {
    final now = DateTime.now();
    final meds =
        await _db.medicationsDao.getActiveMedicationsForPatient(patientId);
    final reminders =
        await _db.remindersDao.getActiveRemindersForPatient(patientId);

    final remindersByMed = <int, List<Reminder>>{};
    for (final r in reminders) {
      remindersByMed.putIfAbsent(r.medicationId, () => []).add(r);
    }

    int count = 0;

    for (int daysAgo = lookbackDays; daysAgo >= 0; daysAgo--) {
      final day = now.subtract(Duration(days: daysAgo));
      final dayDate = DateTime(day.year, day.month, day.day);

      for (final med in meds) {
        // A day outside the prescription's date range has no dose to miss.
        if (!_isPrescribedOn(med, dayDate)) continue;

        final medReminders = remindersByMed[med.id] ?? [];

        // Each slot carries the grace window of the reminder that produced
        // it, so the cutoff is per-dose rather than global.
        final slotsToCheck = medReminders.isEmpty
            ? [(slot: dayDate, reminderId: null, grace: kDefaultGraceMinutes)]
            : medReminders
                .map((r) => (
                      slot: _slotFor(dayDate, r.scheduledTime),
                      reminderId: r.id,
                      grace: r.graceMinutes,
                    ))
                .toList();

        for (final entry in slotsToCheck) {
          // Only mark a dose once its own window has closed.
          final windowEnd =
              entry.slot.add(Duration(minutes: entry.grace));
          if (!now.isAfter(windowEnd)) continue;

          final existing = await _db.adherenceLogsDao.getLogForScheduledDose(
            patientId: patientId,
            medicationId: med.id,
            scheduledAt: entry.slot,
          );
          if (existing != null) continue;

          await _db.adherenceLogsDao.insertLog(
            AdherenceLogsCompanion(
              patientId: Value(patientId),
              medicationId: Value(med.id),
              reminderId: Value(entry.reminderId),
              status: const Value(kStatusMissed),
              scheduledAt: Value(entry.slot),
              isManualEntry: const Value(false),
              isSynced: const Value(false),
            ),
          );
          count++;
        }
      }
    }

    if (count > 0) {
      debugPrint(
        '[Adherence] Auto-marked $count missed dose(s) for patient $patientId.',
      );
      await _riskEngine.calculate(patientId);
      _pushInBackground();
    }
    return count;
  }

  // ── Aggregates ─────────────────────────────────────────────────────────────

  Future<Map<String, int>> getStatusCounts({
    required int patientId,
    required DateTime from,
    required DateTime to,
  }) =>
      _db.adherenceLogsDao
          .getStatusCounts(patientId: patientId, from: from, to: to);
}
