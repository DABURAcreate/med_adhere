import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:mzansi_meds_reminder/l10n/app_localizations.dart';
import 'package:provider/provider.dart';

import '../../../app/router.dart';
import '../../../core/database/app_database.dart';
import '../../../core/notifications/notification_service.dart';
import '../../../core/sync/clinic_sync_controller.dart';
import '../../../providers/session_provider.dart';
import '../../patient/data/dose_window_monitor.dart';
import '../data/auth_repository.dart';
import '../domain/auth_models.dart';
import '../widgets/continue_button.dart';
import '../widgets/med_adhere_header.dart';
import '../widgets/pin_input_row.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  String _pin = '';
  bool _loading = false;
  String? _error;

  Future<void> _onContinue() async {
    if (_pin.length < 4 || _loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });

    final result = await context.read<AuthRepository>().login(_pin);

    if (!mounted) return;
    setState(() => _loading = false);

    switch (result) {
      case AuthSuccess(
        :final role,
        :final userId,
        :final workerClinicName,
        :final workerFullName,
      ):
        if (role == AuthRole.worker) {
          context.read<SessionProvider>().signInAsWorker(
            userId,
            clinicName: workerClinicName,
            fullName: workerFullName,
          );
          // Fetch the clinic now rather than on the next connectivity change,
          // so a worker signing in on a second device sees their patients.
          // Not awaited: the dashboard renders the pull's progress itself.
          context.read<ClinicSyncController>().start();
          context.go(AppRoutes.dashboard);
        } else {
          final patientId = int.parse(userId);
          context.read<SessionProvider>().signInAsPatient(patientId);
          // Auto-mark any past doses that were never logged, then
          // reschedule notifications for the freshly signed-in patient.
          final db = context.read<AppDatabase>();
          final doseWindowMonitor = context.read<DoseWindowMonitor>();
          if (mounted) {
            // Runs an immediate auto-mark pass, then keeps watching windows
            // for as long as the patient stays signed in.
            doseWindowMonitor.start(patientId);
            NotificationService.scheduleAllForPatient(
              db: db,
              patientId: patientId,
            );
          }
          context.go(AppRoutes.patientHome);
        }
      case AuthFailure(:final message):
        setState(() => _error = message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return Scaffold(
      backgroundColor: const Color(0xFFE9E9E9),
      // The number pad takes roughly a third of a small screen. Letting the
      // Scaffold shrink the body and scrolling what is left is what keeps the
      // PIN boxes and the continue button reachable instead of clipped.
      resizeToAvoidBottomInset: true,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            // Clamping rather than bouncing: the content only just exceeds the
            // space the keypad leaves, and a bounce on a PIN pad reads as a
            // glitch rather than as headroom.
            physics: const ClampingScrollPhysics(),
            // Reads 0 while resizeToAvoidBottomInset is true, because the
            // Scaffold has already taken the inset off the body's MediaQuery
            // and off its height. It is here so the screen still scrolls clear
            // of the keypad if that flag is ever turned off.
            padding: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: ConstrainedBox(
              // Keeps filling the viewport, so the layout below still centres
              // and spaces itself on a tall screen instead of bunching up at
              // the top once it is scrollable.
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: IntrinsicHeight(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    const MedAdhereHeader(),
                    const SizedBox(height: 56),

                    Text(
                      l10n.enterYourPin,
                      style: const TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.bold,
                        color: Colors.black,
                      ),
                    ),

                    const SizedBox(height: 56),

                    PinInputRow(
                      length: 4,
                      isObscured: true,
                      onCompleted: (pin) => setState(() => _pin = pin),
                    ),

                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: Text(
                          _error!,
                          style: const TextStyle(
                            color: Colors.red,
                            fontSize: 13,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ],

                    const SizedBox(height: 33),

                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: _loading
                            ? const CircularProgressIndicator()
                            : ContinueButton(
                                onPressed: _pin.length == 4
                                    ? _onContinue
                                    : null,
                              ),
                      ),
                    ),

                    const Spacer(),

                    // New-patient activation entry point
                    TextButton(
                      onPressed: () => context.go(AppRoutes.registrationCode),
                      child: Text(
                        l10n.loginNewPatient,
                        style: const TextStyle(
                          fontSize: 13,
                          color: Color(0xFF1A7E95),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),

                    // Worker registration entry point
                    Padding(
                      padding: const EdgeInsets.only(bottom: 24),
                      child: TextButton(
                        onPressed: () =>
                            context.push(AppRoutes.workerRegistration),
                        child: Text(
                          l10n.loginWorkerRegister,
                          style: const TextStyle(
                            fontSize: 13,
                            color: Color(0xFF165B9E),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
