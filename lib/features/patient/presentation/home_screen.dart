import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:mzansi_meds_reminder/l10n/app_localizations.dart';
import 'package:provider/provider.dart';

import '../../../providers/session_provider.dart';
import '../data/adherence_repository.dart';
import '../data/dose_window_monitor.dart';
import '../data/patient_repository.dart';
import '../domain/today_dose_item.dart';
import '../widgets/dose_card.dart';
import '../widgets/scaffold.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    // Close any windows that elapsed before this screen opened, and make sure
    // the periodic check is running for this patient. Deferred to after the
    // first frame so the dose list paints without waiting on the DB pass.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final patientId = context.read<SessionProvider>().currentPatientId;
      if (patientId == null) return;
      context.read<DoseWindowMonitor>().start(patientId);
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Timers are frozen while backgrounded, so windows that closed in the
    // meantime are only caught on resume.
    if (state == AppLifecycleState.resumed) {
      context.read<DoseWindowMonitor>().checkNow();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final patientId = context.watch<SessionProvider>().currentPatientId;
    final l10n = AppLocalizations.of(context)!;

    if (patientId == null) {
      return Scaffold(
        body: Center(child: Text(l10n.noPatientSession)),
      );
    }

    return MainScaffold(
      title: l10n.todaysDoses,
      currentIndex: 0,
      body: StreamBuilder(
        stream: context.read<PatientRepository>().watchPatient(patientId),
        builder: (context, patientSnap) {
          if (patientSnap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }

          final patient = patientSnap.data;
          if (patient == null) {
            return Center(
              child: Text(l10n.patientNotFound),
            );
          }

          return StreamBuilder<List<TodayDoseItem>>(
            stream: context
                .read<AdherenceRepository>()
                .watchTodayDoses(patientId),
            builder: (context, dosesSnap) {
              final doses = dosesSnap.data ?? [];

              final total = doses.length;
              // Late counts as taken for progress, matching the risk engine.
              final taken = doses
                  .where((d) =>
                      d.status == DoseStatus.taken ||
                      d.status == DoseStatus.late)
                  .length;
              final missed =
                  doses.where((d) => d.status == DoseStatus.missed).length;
              final skipped =
                  doses.where((d) => d.status == DoseStatus.skipped).length;
              final pending =
                  doses.where((d) => d.status == DoseStatus.pending).length;
              final progress = total == 0 ? 0.0 : taken / total;

              return Container(
                color: Colors.white,
                child: Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // ── Greeting ──────────────────────────────────────────
                      Text(
                        l10n.greetingHi(patient.fullName),
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.bold,
                          color: Colors.black,
                        ),
                      ),

                      const SizedBox(height: 4),

                      Text(
                        DateFormat('EEEE, d MMMM yyyy').format(DateTime.now()),
                        style: const TextStyle(
                          fontSize: 14,
                          color: Colors.grey,
                          fontWeight: FontWeight.w500,
                        ),
                      ),

                      const SizedBox(height: 14),

                      // ── Progress bar ──────────────────────────────────────
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Text(
                            l10n.todayProgress,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: Colors.black,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(10),
                              child: Container(
                                height: 14,
                                decoration: BoxDecoration(
                                  border: Border.all(color: Colors.black),
                                  borderRadius: BorderRadius.circular(10),
                                  color: const Color(0xFFA9A9A9),
                                ),
                                child: LinearProgressIndicator(
                                  value: progress,
                                  backgroundColor: const Color(0xFFA9A9A9),
                                  valueColor:
                                      const AlwaysStoppedAnimation<Color>(
                                    Color(0xFF2ED39E),
                                  ),
                                  minHeight: 14,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            total == 0
                                ? '—'
                                : '${(progress * 100).round()}%',
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: Colors.black54,
                            ),
                          ),
                        ],
                      ),

                      const SizedBox(height: 10),

                      // ── Summary counts ────────────────────────────────────
                      if (total > 0)
                        Row(
                          mainAxisAlignment: MainAxisAlignment.start,
                          children: [
                            _CountBadge(
                              count: taken,
                              label: l10n.taken,
                              color: const Color(0xFF4CAF50),
                            ),
                            const SizedBox(width: 10),
                            _CountBadge(
                              count: missed,
                              label: l10n.missed,
                              color: const Color(0xFFFF0000),
                            ),
                            const SizedBox(width: 10),
                            _CountBadge(
                              count: pending,
                              label: l10n.pending,
                              color: const Color(0xFFFFC107),
                            ),
                            if (skipped > 0) ...[
                              const SizedBox(width: 10),
                              _CountBadge(
                                count: skipped,
                                label: l10n.skipped,
                                color: const Color(0xFF757575),
                              ),
                            ],
                          ],
                        ),

                      const SizedBox(height: 16),

                      // ── Dose list ─────────────────────────────────────────
                      Expanded(
                        child: doses.isEmpty
                            ? Center(
                                child: Text(
                                  l10n.noActiveMedications,
                                  style: const TextStyle(
                                    fontSize: 15,
                                    color: Colors.grey,
                                  ),
                                ),
                              )
                            : ListView.separated(
                                itemCount: doses.length,
                                separatorBuilder: (_, _) =>
                                    const SizedBox(height: 14),
                                itemBuilder: (context, index) {
                                  final dose = doses[index];
                                  return DoseCard(
                                    medicationName: dose.medicationName,
                                    doseTime: dose.doseTime,
                                    status: dose.status,
                                    scheduledAt: dose.scheduledAt,
                                    windowEnd: dose.windowEnd,
                                    loggedAt: dose.loggedAt,
                                    // Withheld once the slot is logged or its
                                    // window has shut.
                                    onTaken: dose.isLocked
                                        ? null
                                        : () {
                                            context
                                                .read<AdherenceRepository>()
                                                .markDoseTaken(
                                                  patientId: patientId,
                                                  medicationId:
                                                      dose.medicationId,
                                                  scheduledAt: dose.scheduledAt,
                                                  reminderId: dose.reminderId,
                                                  graceMinutes:
                                                      dose.graceMinutes,
                                                    );
                                          },
                                  );
                                },
                              ),
                      ),
                    ],
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

// ── Count badge ───────────────────────────────────────────────────────────────

class _CountBadge extends StatelessWidget {
  final int count;
  final String label;
  final Color color;

  const _CountBadge({
    required this.count,
    required this.label,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 4),
        Text(
          '$count $label',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: color == const Color(0xFFFFC107) ? Colors.black54 : color,
          ),
        ),
      ],
    );
  }
}
