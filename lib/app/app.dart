import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:go_router/go_router.dart';
import 'package:mzansi_meds_reminder/l10n/app_localizations.dart';
import 'package:provider/provider.dart';

import '../core/sync/clinic_sync_controller.dart';
import '../core/sync/sync_service.dart';
import '../core/utils/constants.dart';
import '../providers/locale_provider.dart';
import '../providers/session_provider.dart';
import 'router.dart';
import 'theme.dart';

class MedAdhereApp extends StatefulWidget {
  const MedAdhereApp({super.key});

  @override
  State<MedAdhereApp> createState() => _MedAdhereAppState();
}

class _MedAdhereAppState extends State<MedAdhereApp>
    with WidgetsBindingObserver {
  late final GoRouter _router;

  /// When the last resume-triggered sync ran, so switching back and forth
  /// between apps does not fire a Firestore round trip each time.
  DateTime? _lastResumeSync;

  @override
  void initState() {
    super.initState();
    // Watched at the app root rather than per screen: a dose logged offline
    // has to go up when the phone comes back, whichever screen is open, and
    // the worker's dashboard has to catch up whichever tab they left it on.
    WidgetsBinding.instance.addObserver(this);
    _router = GoRouter(
      initialLocation: '/',
      debugLogDiagnostics: true,
      routes: AppRouter.routes,
      redirect: AppRouter.redirect,
      // Re-evaluate redirect whenever SessionProvider changes.
      refreshListenable: RouterRefresh(context.read<SessionProvider>()),
      errorBuilder: (context, state) => Scaffold(
        body: Center(child: Text('Page not found: ${state.uri}')),
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state != AppLifecycleState.resumed) return;

    final now = DateTime.now();
    final last = _lastResumeSync;
    if (last != null && now.difference(last) < kResumeSyncMinInterval) return;
    _lastResumeSync = now;

    final session = context.read<SessionProvider>();
    if (session.isWorker) {
      // Pushes, then re-pulls the clinic, so the dashboard reflects doses the
      // patients logged while this app was in the background.
      context.read<ClinicSyncController>().refresh(fullSync: true);
    } else {
      // Not awaited, and failure needs no handling: SyncService returns rather
      // than throws, and an unsent row stays queued.
      unawaited(context.read<SyncService>().sync());
    }
  }

  @override
  Widget build(BuildContext context) {
    final localeProvider = context.watch<LocaleProvider>();

    return MaterialApp.router(
      title: 'MedAdhere',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      routerConfig: _router,
      locale: localeProvider.locale,
      supportedLocales: const [
        Locale('en'),
        Locale('zu'),
        Locale('xh'),
      ],
      localeResolutionCallback: (locale, supportedLocales) {
        if (locale == null) return const Locale('en');
        for (final supported in supportedLocales) {
          if (supported.languageCode == locale.languageCode) return supported;
        }
        return const Locale('en');
      },
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
    );
  }
}

/// Bridges a ChangeNotifier to GoRouter's Listenable interface so the router
/// re-evaluates its redirect whenever SessionProvider notifies.
class RouterRefresh extends ChangeNotifier {
  RouterRefresh(Listenable listenable) {
    listenable.addListener(notifyListeners);
  }
}
