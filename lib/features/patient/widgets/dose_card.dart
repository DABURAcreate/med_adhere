import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:mzansi_meds_reminder/l10n/app_localizations.dart';

import '../domain/today_dose_item.dart';

/// One dose slot on the patient home screen.
///
/// Taken is the only action, and only while the dose window is open. There is
/// no Missed action: a miss is recorded automatically once the window closes,
/// and such a card renders read-only.
///
/// [DoseStatus.skipped] is still rendered — logs carrying it exist from
/// earlier versions and arrive from sync — but the card no longer offers a
/// way to create one.
class DoseCard extends StatelessWidget {
  final String medicationName;

  /// Scheduled dose time as HH:mm, e.g. "08:00".
  final String doseTime;

  final DoseStatus status;
  final DateTime? loggedAt;

  /// The exact scheduled DateTime for this slot.
  final DateTime scheduledAt;

  /// The moment this dose's grace window shuts.
  final DateTime windowEnd;

  final VoidCallback? onTaken;

  const DoseCard({
    super.key,
    required this.medicationName,
    required this.doseTime,
    required this.status,
    required this.scheduledAt,
    required this.windowEnd,
    this.loggedAt,
    this.onTaken,
  });

  bool get _isPending => status == DoseStatus.pending;

  /// Window end as HH:mm, for the "08:00 – 09:00" range label.
  String get _windowEndTime =>
      '${windowEnd.hour.toString().padLeft(2, '0')}:'
      '${windowEnd.minute.toString().padLeft(2, '0')}';

  /// True for a pending dose whose window is open and shuts within the next
  /// 15 minutes, so the patient gets a nudge before it does.
  bool get _isClosingSoon {
    if (!_isPending) return false;
    final now = DateTime.now();
    return !now.isAfter(windowEnd) &&
        windowEnd.difference(now) <= const Duration(minutes: 15);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final hasTime = doseTime != '--:--';

    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      color: const Color(0xFF1A8FA3),
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // ── Top row: name + status chip ─────────────────────────────────
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    medicationName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                      color: Colors.black,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _StatusChip(status: status, isClosingSoon: _isClosingSoon),
              ],
            ),

            const SizedBox(height: 8),

            // ── Window / logged-at row ───────────────────────────────────────
            // A pending dose shows the range it can still be taken in; a
            // logged one shows when it was actually logged.
            Row(
              children: [
                Text(
                  _isPending ? l10n.doseWindowLabel : l10n.loggedAtLabel,
                  style: const TextStyle(
                    fontSize: 14,
                    color: Colors.white,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                Expanded(
                  child: Text(
                    _timeLabel(l10n, hasTime),
                    style: const TextStyle(
                      fontSize: 14,
                      color: Color(0xFFAEFF00),
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),

            // ── Why this card is read-only ───────────────────────────────────
            if (status == DoseStatus.missed) ...[
              const SizedBox(height: 4),
              Row(
                children: [
                  const Icon(
                    Icons.lock_clock,
                    size: 13,
                    color: Colors.white70,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      hasTime
                          ? l10n.windowClosedAt(_windowEndTime)
                          : l10n.windowClosed,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.white70,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ],

            const SizedBox(height: 16),

            // ── Image + actions ──────────────────────────────────────────────
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Image.asset(
                  'assets/images/MEDICINE.png',
                  height: 110,
                  width: 95,
                  fit: BoxFit.contain,
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: _isPending
                        ? _ActionButton(
                            label: l10n.takenButton,
                            icon: Icons.check_circle_rounded,
                            activeColor: const Color(0xFF4CAF50),
                            onPressed: onTaken,
                          )
                        // Window shut or already logged — nothing to act on.
                        : _ResolvedBadge(status: status),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _timeLabel(AppLocalizations l10n, bool hasTime) {
    if (_isPending) {
      return hasTime ? l10n.doseWindowRange(doseTime, _windowEndTime) : '—';
    }
    if (loggedAt != null) return DateFormat('hh:mm a').format(loggedAt!);
    return hasTime ? doseTime : '—';
  }
}

// ── Status chip ──────────────────────────────────────────────────────────────

class _StatusChip extends StatelessWidget {
  final DoseStatus status;
  final bool isClosingSoon;

  const _StatusChip({required this.status, required this.isClosingSoon});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final (label, bg) = switch (status) {
      DoseStatus.taken => (l10n.taken, const Color(0xFF4CAF50)),
      DoseStatus.late => (l10n.statusLate, const Color(0xFFE65100)),
      DoseStatus.skipped => (l10n.skipped, const Color(0xFF757575)),
      DoseStatus.missed => (l10n.missed, const Color(0xFFFF0000)),
      DoseStatus.pending when isClosingSoon =>
        (l10n.statusClosingSoon, const Color(0xFFE65100)),
      DoseStatus.pending => (l10n.pending, const Color(0xFFFFC107)),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.w800,
        ),
      ),
    );
  }
}

// ── Resolved badge — replaces the buttons once a dose is settled ─────────────

class _ResolvedBadge extends StatelessWidget {
  final DoseStatus status;

  const _ResolvedBadge({required this.status});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final (label, icon, color) = switch (status) {
      DoseStatus.taken => (
          l10n.taken,
          Icons.check_circle_rounded,
          const Color(0xFF4CAF50),
        ),
      DoseStatus.late => (
          l10n.statusLate,
          Icons.check_circle_outline_rounded,
          const Color(0xFFE65100),
        ),
      DoseStatus.skipped => (
          l10n.skipped,
          Icons.remove_circle_rounded,
          const Color(0xFF757575),
        ),
      DoseStatus.missed => (
          l10n.missed,
          Icons.cancel_rounded,
          const Color(0xFFFF0000),
        ),
      DoseStatus.pending => (l10n.pending, Icons.schedule, const Color(0xFFFFC107)),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(50),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: Colors.white),
          const SizedBox(width: 6),
          Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Action button ─────────────────────────────────────────────────────────────

class _ActionButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color activeColor;
  final VoidCallback? onPressed;

  const _ActionButton({
    required this.label,
    required this.icon,
    required this.activeColor,
    this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 36,
      child: ElevatedButton.icon(
        onPressed: onPressed,
        icon: Icon(icon, size: 14),
        label: Text(label),
        style: ElevatedButton.styleFrom(
          backgroundColor: activeColor.withAlpha(160),
          foregroundColor: Colors.white,
          disabledBackgroundColor: activeColor.withAlpha(90),
          disabledForegroundColor: Colors.white70,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(50),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          textStyle: const TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 11,
          ),
          elevation: 2,
        ),
      ),
    );
  }
}
