/// UI-facing status for a single dose slot on today's home screen.
///
/// Maps from the DB status strings onto the states the home-screen card
/// renders. [missed] is never the result of a patient action — it is written
/// automatically once a dose window closes with no log, so a missed card is
/// always read-only.
enum DoseStatus {
  /// Window is still open — the patient can log Taken or Skipped.
  pending,

  /// Logged inside the window.
  taken,

  /// Logged after the window closed.
  late,

  /// Patient deliberately skipped the dose.
  skipped,

  /// Window closed with no log. Automatic only.
  missed,
}

/// One row in the home-screen dose list.
///
/// Built by [AdherenceRepository.watchTodayDoses] by joining an active
/// medication's reminder (dose time slot) with today's adherence log (if any).
/// When no log exists and the window is still open, [status] is
/// [DoseStatus.pending] and [loggedAt] / [logId] are null.
///
/// Each dose has a window running from [scheduledAt] to [windowEnd]
/// ([graceMinutes] after the scheduled time). The window governs everything:
/// whether the patient may still act, whether a dose logged now counts as
/// taken or late, and when the auto-mark pass may record a miss.
class TodayDoseItem {
  final int patientId;
  final int medicationId;
  final String medicationName;

  /// Scheduled dose time as HH:mm string, e.g. "08:00".
  /// "--:--" when the medication has no reminders configured.
  final String doseTime;

  final int? reminderId;
  final DoseStatus status;

  /// Exact datetime for this dose slot: today's date + [doseTime].
  final DateTime scheduledAt;

  /// Length of the grace window in minutes, from the reminder row.
  final int graceMinutes;

  /// When the dose was logged (takenAt for taken/late; updatedAt otherwise).
  final DateTime? loggedAt;
  final int? logId;

  /// The moment the window shuts. A dose may be logged up to here as 'taken';
  /// after this it is 'late' if logged at all, 'missed' if not.
  DateTime get windowEnd =>
      scheduledAt.add(Duration(minutes: graceMinutes));

  /// True while the patient may still log this dose as on-time.
  bool get isWindowOpen {
    final now = DateTime.now();
    return !now.isBefore(scheduledAt) && !now.isAfter(windowEnd);
  }

  /// True once the window has shut, whatever the log says.
  bool get isWindowClosed => DateTime.now().isAfter(windowEnd);

  /// Window end as HH:mm, for the "08:00 – 09:00" range label.
  String get windowEndTime {
    if (doseTime == '--:--') return '--:--';
    final e = windowEnd;
    return '${e.hour.toString().padLeft(2, '0')}:'
        '${e.minute.toString().padLeft(2, '0')}';
  }

  /// True when a log already exists for the exact slot, or the window has
  /// closed — either way the card takes no further input.
  bool get isLocked => status != DoseStatus.pending;

  const TodayDoseItem({
    required this.patientId,
    required this.medicationId,
    required this.medicationName,
    required this.doseTime,
    this.reminderId,
    required this.status,
    required this.scheduledAt,
    required this.graceMinutes,
    this.loggedAt,
    this.logId,
  });
}
