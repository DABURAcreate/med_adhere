import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:mzansi_meds_reminder/l10n/app_localizations.dart';
import 'package:provider/provider.dart';

import '../../../app/router.dart';
import '../../../core/database/app_database.dart';
import '../../../core/notifications/notification_service.dart';
import '../../../providers/session_provider.dart';
import '../../patient/data/dose_window_monitor.dart';
import '../data/auth_repository.dart';
import '../domain/auth_models.dart';
import '../widgets/continue_button.dart';
import '../widgets/med_adhere_header.dart';
import '../widgets/pin_input_row.dart';

class PinSetupScreen extends StatefulWidget {
  final int patientId;

  const PinSetupScreen({super.key, required this.patientId});

  @override
  State<PinSetupScreen> createState() => _PinSetupScreenState();
}

class _PinSetupScreenState extends State<PinSetupScreen> {
  String _pin = '';
  String _confirm = '';
  bool _loading = false;
  String? _error;

  Future<void> _onContinue() async {
    if (_pin.length < 4 || _confirm.length < 4 || _loading) return;

    if (_pin != _confirm) {
      setState(() => _error = AppLocalizations.of(context)!.pinMismatch);
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });

    final result = await context.read<AuthRepository>().setupPin(
      widget.patientId,
      _pin,
    );

    if (!mounted) return;
    setState(() => _loading = false);

    switch (result) {
      case AuthSuccess(:final userId):
        final patientId = int.parse(userId);
        if (!mounted) return;
        context.read<SessionProvider>().signInAsPatient(patientId);
        // Request notification permission and schedule reminders.
        await NotificationService.requestPermissions();
        if (!mounted) return;
        NotificationService.scheduleAllForPatient(
          db: context.read<AppDatabase>(),
          patientId: patientId,
        );
        // Start watching dose windows for the newly activated patient.
        context.read<DoseWindowMonitor>().start(patientId);
        context.go(AppRoutes.patientHome);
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

                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          l10n.createPin,
                          style: const TextStyle(
                            fontSize: 24,
                            fontWeight: FontWeight.bold,
                            color: Colors.black,
                          ),
                        ),
                      ),
                    ),

                    PinInputRow(
                      length: 4,
                      isObscured: true,
                      onCompleted: (pin) => setState(() => _pin = pin),
                    ),

                    const SizedBox(height: 24),

                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          l10n.confirmPinLabel,
                          style: const TextStyle(
                            fontSize: 24,
                            fontWeight: FontWeight.bold,
                            color: Colors.black,
                          ),
                        ),
                      ),
                    ),

                    PinInputRow(
                      length: 4,
                      isObscured: true,
                      onCompleted: (pin) => setState(() => _confirm = pin),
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
                                onPressed:
                                    (_pin.length == 4 && _confirm.length == 4)
                                    ? _onContinue
                                    : null,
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
