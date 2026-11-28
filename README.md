# Mzansi Meds Reminder (MedAdhere)

An offline-first Flutter app for tracking medication adherence in Southern African clinics. Patients log their daily doses on their own phone; healthcare workers register patients, assign medication schedules, and monitor a clinic-wide risk dashboard. Everything works without a network connection and syncs to Cloud Firestore when connectivity returns.

The app is built around chronic-treatment adherence (HIV, TB, hypertension), where a missed-dose pattern is the signal that matters clinically. A local risk engine converts each patient's dose history into a 0–100 score and a low/medium/high level, so the worker dashboard can surface the patients who need a follow-up call first.

- **Package name:** `mzansi_meds_reminder` · **Version:** 1.0.0+1
- **Dart SDK:** ^3.9.2 · **Platforms:** Android, iOS, macOS, Windows, Linux, Web

## How it works

### Two roles, two route trees

The app serves two user types whose routes never overlap, enforced by a `redirect` guard in `lib/app/router.dart`:

| | Patients | Healthcare workers |
|---|---|---|
| Routes | `/patient/*` | `/worker/*` |
| Identity | `int` patient ID, row in local SQLite | `String` worker ID, document in Firestore |
| Onboarding | 5-digit activation code issued by a worker, then PIN setup | Self-registration on `/register-worker` |
| Offline login | Always (PIN hash in local DB) | After first online login (credentials cached to `workers_cache.json`) |

The router sends authenticated users away from auth screens to their role's home, unauthenticated users to `/login`, workers away from `/patient/*`, and patients away from `/worker/*`. `RouterRefresh` in `lib/app/app.dart` re-evaluates the guard whenever `SessionProvider` notifies.

### Onboarding and auth flow

```
Language select (/) ──> Login (/login) ──> role home
                   └──> Registration code (/registration-code) ──> PIN setup ──> patient home
                   └──> Worker registration (/register-worker) ──> dashboard
```

A worker registers a patient, which generates a unique 5-digit activation code and pushes the patient, their medications, and their reminders to Firestore (`activation_codes/{code}` is a one-document-per-code index for O(1) lookup). The patient enters that code on their own device; the app pulls their record and schedule down into local SQLite, and PIN setup marks the code as used.

`AuthRepository.login` resolves a PIN through four phases, in order:

1. **Local SQLite patients** — the primary, fully offline path.
2. **Cached workers** — `workers_cache.json`, so a worker who has logged in once works offline.
3. **Firestore workers** — online; worker accounts are cloud-only, and a match is cached locally for next time.
4. **Firestore patient recovery** — online; lets a patient sign in on a replacement device without their activation code.

PINs are hashed with SHA-256 (`AuthService.hashPin`). This is deliberate and documented in-code as acceptable for a device-local 4-digit PIN, and is the thing to revisit first for production — see [Security notes](#security-notes).

### Risk engine

`RiskEngine` (`lib/features/risk_assessment/domain/risk_engine.dart`) runs after every dose log, after an auto-mark pass, and — on whichever device pulled them — after a sync brings down dose logs it had not seen. It reads the 30-day log window and computes:

- **Adherence rate** — `(taken + late) / (all doses − skipped)`. Late doses count as taken; explicitly skipped doses leave the denominator, because the patient made a deliberate decision where a miss did not.
- **Consecutive missed days** — the current run of calendar days where no dose was taken or late.
- **7-day recency** — the same rate over the last week, so a recent collapse outranks a good month.
- **Streak** — current run of adherent days, shown to the patient as encouragement.

Thresholds (in `lib/core/utils/constants.dart`):

| Level | Condition |
|---|---|
| **High** | adherence < 50% **or** ≥ 4 consecutive missed days |
| **Medium** | adherence < 80% **or** ≥ 2 consecutive missed days **or** last-7-day rate < 60% |
| **Low** | otherwise |

The result is written back to the patient row (`riskLevel`, `riskScore`, `adherencePercentage30Days`, `takenDoses30Days`, `missedDoses30Days`, `lastAdherenceLogAt`) so the worker dashboard can sort and filter without re-running the engine per row. `RiskResult` also carries human-readable `reasons` and a `recommendation`, consumed by `RiskLevelScreen`.

### Dose windows

A dose is not a single instant but a window. Each reminder carries a scheduled
time and a `graceMinutes` column (default `kDefaultGraceMinutes` = 60), so an
08:00 reminder can be logged from 08:00 until 09:00.

The window decides every status:

| Patient action | Inside the window | After the window |
|---|---|---|
| Taps **Taken** | `taken` | `late`, with the overshoot in `minutesLate` |
| Does nothing | still pending | `missed`, recorded automatically |

Taken is the only action the card offers. Nothing in the UI writes
`'skipped'` any more, but the status is still read everywhere — the risk engine
keeps excluding it from the adherence denominator, and the dose card still
renders it — because logs carrying it exist from earlier versions and arrive
over sync. `AdherenceRepository.markDoseSkipped` remains as a repository
capability with no caller.

**A miss is never a patient action.** There is no Missed button, and no manual
code path that writes `'missed'` — it is the absence of a decision, recorded by
`AdherenceRepository.autoMarkPastDoses` once a window closes with no log for
that `(patientId, medicationId, scheduledAt)`. Inserts go through
`insertOrIgnore` against that unique key, so replays and overlapping passes
cannot duplicate a row.

That pass runs in five places, so a window closing is never missed:

- at startup, for a restored session (`main.dart`)
- immediately after a patient signs in or activates (login / PIN setup)
- when the patient home screen loads
- every `kDoseWindowCheckInterval` (1 minute) while the app is open
- on app resume, since timers are frozen while backgrounded

`DoseWindowMonitor` owns the timer and the immediate pass; it is provided to the
widget tree and stopped on logout. The pass re-runs the risk engine whenever it
writes anything, so `riskLevel` and `riskScore` on the patient row stay correct
without the patient touching the app. The risk formula itself is unchanged.

Slot generation is bounded by each medication's `startDate` / `endDate`, so a
course that has not started — or has already ended — contributes no dose to
miss. Without that bound the lookback window would invent slots for days before
the prescription existed and auto-mark them all missed, dragging the risk score
down. The home screen's today list applies the same bound, so both views agree.

### Which patients a worker sees

The worker patient list, dashboard stats and reports are all scoped to the worker's clinic, which `SessionProvider` carries from the worker record and `register_patient_screen` stamps onto every patient it creates (`patients.clinic_name`).

That match is deliberately inclusive — `PatientsDao._inClinic`:

- trimmed and case-insensitive, so `Mbombela Clinic` and `mbombela clinic ` are one clinic;
- patients with **no** clinic recorded are included. `clinic_name` only arrived in schema v4, and it stays null whenever the registering worker has no clinic set, so an exact match hid rows that genuinely belong to the caseload.

A patient stamped with a *different* clinic is still excluded, so clinic separation holds. A worker with no clinic name of their own sees every patient on the device.

A worker signing in on a second device, or after a reinstall, gets their clinic downloaded rather than an empty list — see [Working across devices](#working-across-devices).

### Deleting a patient

A worker can delete a patient from the patient detail screen, or by long
pressing a row in the patient list. Both go through the same two-step
confirmation: the first dialog names the patient and spells out that their
whole dose history goes with them, the second asks them to confirm that
specific consequence. Neither dialog is dismissible by tapping outside.

`PatientMgmtRepository.deletePatient` does the local work in a single
transaction: read the patient's reminders while they still exist, cancel each
scheduled notification by its stored ID, queue the remote cleanup, then delete
the patient row and let the existing foreign key cascades take their
medications, reminders and adherence logs.

Two deliberate choices in that sequence:

- **Cancelling notifications is best-effort.** A failed cancel is logged and
  skipped rather than aborting the delete — a stale notification for a patient
  who no longer exists is a smaller problem than a patient the worker cannot
  remove.
- **Firestore is handled after the transaction commits.** Network I/O has no
  place inside a DB transaction, and the local delete must not be hostage to
  connectivity.

When online, the patient document, their medications, reminders and
adherence_logs, and their `activation_codes` document are all deleted in one
batch. When that cannot run, the `pending_deletions` row stays unsynced and
`SyncService` retries on the next online transition — **before** its normal
push, since pushing rows for a just-deleted patient would recreate the very
documents the deletion is meant to remove. The UI says which happened: the
snackbar distinguishes a completed delete from one queued for later.

`pending_deletions` holds the patient's ID, their activation code and the
deletion time. It has no foreign key to `patients` on purpose — the row it
refers to is already gone — and it copies in the activation code for the same
reason. Child documents are found remotely by their `patientId` field rather
than by ID, because the local rows that held those IDs no longer exist.

Deletion is worker-only. The `/worker/*` route guard already keeps patients off
these screens, and the repository re-checks `SessionProvider.isWorker` so the
rule holds for any future caller. It throws rather than using `assert`, since
`assert` is stripped from release builds and this operation is irreversible.

### Offline sync

`SyncService` runs a push-then-pull cycle. It is triggered from five places, because waiting on a connectivity flip meant a phone that was online the whole time never synced at all:

| Trigger | Wired in | Why |
|---|---|---|
| A dose is logged | `AdherenceRepository` | The one thing the worker's dashboard cannot be late with. Fired without `await`, so tapping "Taken" never waits on the network. |
| App startup | `main.dart` | Sends whatever queued up while the app was shut. |
| Return to the foreground | `app.dart` (`AppLifecycleState.resumed`) | Throttled to one sync per `kResumeSyncMinInterval` (30s), so app-switching does not fire a round trip each time. |
| Worker login / restored worker session | `ClinicSyncController.start` | Pushes, then pulls the whole clinic. |
| Pull-to-refresh | Worker dashboard and patient list | The worker explicitly asking for both halves. |
| Offline → online transition | `main.dart` | The original trigger, still there. |

The cycle itself:

- **Push** — every row with `isSynced = false` across all four tables goes up with `SetOptions(merge: true)`, then is marked synced.
- **Pull** — documents with `updatedAt` newer than the last sync timestamp come down, across **all four** tables. Patients are refreshed but not inserted here; child rows are inserted, since a new medication for a patient already held is an edit to data this device has a copy of.
- **Risk recomputation** — after a pull brings down dose logs, `RiskEngine` is re-run for each patient whose history changed. The risk summary on a patient row is a cache of their logs, computed by whichever device wrote it from whatever history *it* had; the worker dashboard sorts and triages on exactly those fields, so trusting the pulled copy means ranking patients on arithmetic done elsewhere against a shorter history. `SyncService` takes this as a callback rather than importing `RiskEngine`, so `core/` does not reach up into a feature module.
- **Conflict resolution** — `ConflictResolver.remoteWins` is last-write-wins, except that a dirty local row (`isSynced = false`) always beats the remote version.
- **Offline** — a cycle with no network returns `SyncResult.offline()` rather than failing. Rows stay `isSynced = false` for the next pass, so every caller can fire it blind.
- The last-sync timestamp persists to `last_sync.json` in the app documents directory; a missing file reads as `DateTime(2000)`, so the first sync pulls everything.

`SyncService` deliberately omits patient PIN hashes from the `patients` payload, and never reads the field back either — see [Working across devices](#working-across-devices).

### Working across devices

A worker's dashboard and patient list read local SQLite, so on a device that did not register the patients there is nothing to show until the clinic is downloaded. `SyncService.pullClinicPatients(workerId, clinicName)` does that: it fetches every patient document stamped with the clinic, then their medications, reminders and adherence logs, and upserts the lot with `isSynced = true`. Unlike the ordinary pull it ignores the `last_sync.json` watermark — the question is "what does this clinic have", not "what changed", and a device that has never held these rows has no useful watermark.

It runs **immediately after a worker logs in and at startup when a worker session is restored**, not only on a connectivity transition, which on an already-online device may not arrive for hours. `ClinicSyncController` (a `ChangeNotifier` in the Provider tree) owns that lifecycle and the state both screens render: a spinner on the first pull, a last-synced line, an offline banner, and an empty state that distinguishes "this clinic has no patients" from "nothing has been downloaded yet". Pull-to-refresh on either screen runs a full cycle, so the worker's own pending edits go out as well.

**Identity across devices.** Local row IDs are per-device autoincrement values, so patient 3 on one phone is a different person from patient 3 on another. Every synced table carries `remoteId` — the Firestore document ID — and that is what an incoming document is matched on. Child documents name their parent with `patientRemoteId` / `medicationRemoteId` / `reminderRemoteId` for the same reason; the older `patientId` / `medicationId` integer fields are still written and still read as a fallback, so documents from either generation of the push resolve. A row whose `remoteId` is null is matched by natural key instead — a patient's registration code, a medication's name and start date, a reminder's time of day, a log's dose slot — and has its `remoteId` backfilled, so a database that predates the column heals as it syncs.

**PIN hashes are never pulled.** Activation writes a patient's hash to their patient document so they can recover their account on a new phone; a worker's device has no use for it, so the upsert does not read the field, inserts with an empty `pinHash`, and leaves an existing local hash alone on update.

Two limits worth knowing: Firestore string equality is case-sensitive, so `pullClinicPatients` needs the clinic name to match what was stamped on the documents exactly (local filtering is forgiving — see [Which patients a worker sees](#which-patients-a-worker-sees)); and the incremental pull queries whole collections by `updatedAt` rather than by clinic, so a device downloads other clinics' changed documents and discards the ones it cannot attribute.

### Notifications

`NotificationService` schedules one daily repeating local notification per active reminder, using the reminder's `HH:mm` and `AndroidScheduleMode.inexactAllowWhileIdle` — so no `SCHEDULE_EXACT_ALARM` permission is needed on Android 12+. `scheduleAllForPatient` cancels and reschedules a patient's whole set, and is called after sign-in, after reminder settings are saved, and at startup for a restored session. Notification IDs are stored on the reminder row so individual notifications can be cancelled later. Tapping a notification currently only logs its payload; deep-linking to the dose is not wired up.

## Status

### Working

- **Auth** — language selection, worker self-registration, activation-code onboarding, PIN setup, four-phase PIN login, session persistence across restarts, offline worker login via local credential cache.
- **Patient** — home screen with today's doses, dose logging (Taken only, with `late` and `missed` derived from the dose window), medication detail, month-view adherence calendar, risk level screen with score and recommendations, reminder settings that persist to the DB and reschedule notifications.
- **Worker** — clinic dashboard with stats and adherence trend, patient list with risk badges and search, patient registration (generates activation code, pushes to Firestore), patient detail, medication schedule management, patient deletion (worker-only, two-step confirm, offline-queued remote cleanup).
- **Risk engine** — full calculation, persisted risk summary on the patient row.
- **Sync** — queued patient deletions pushed first, then push for all four tables, pull for patients and adherence logs, last-write-wins conflict resolution, connectivity-triggered.
- **Notifications** — initialisation, permission requests, daily scheduling, cancellation, reschedule-on-change.
- **Caregiver linking** — persists locally and pushes to Firestore.
- **Reports** — per-patient and clinic-wide adherence reports, PDF and CSV export with sharing.
- **Dose windows** — every dose has a grace window; misses are recorded automatically once it closes, at startup, on a periodic timer, on resume, and when the home screen loads.

### Incomplete

- **Follow-up screen** (`/worker/patients/:id/follow-up`) — still static mock UI. Patient name, clinic code, and risk level are hardcoded constants, and saving is a 900 ms `Future.delayed` followed by a success sheet. Nothing is persisted, and there is no follow-ups table in the schema.
- **isiXhosa localisation** — `xh` is listed in `supportedLocales`, but there is no `app_xh.arb` and no generated Xhosa delegate, so selecting Xhosa silently falls back to English.
- **isiZulu localisation** — 17 keys untranslated as of the patient-deletion change (`flutter gen-l10n` reports the count); untranslated keys fall back to English.
- **Tests** — `test/dose_window_test.dart` covers the dose-window rules, `test/delete_patient_test.dart` the deletion cascade, offline queue and role guard, `test/clinic_visibility_test.dart` which patients a worker's clinic filter shows, `test/clinic_sync_test.dart` the cross-device identity and conflict rules, `test/clinic_sync_widgets_test.dart` the sync status line and banner, and `test/sync_triggers_test.dart` the push-on-log and post-pull risk recomputation (75 passing tests against an in-memory SQLite DB). `test/widget_test.dart` is still the unmodified Flutter counter template and **fails**: `MedAdhereApp` needs its Provider tree to pump, so the test has no `MultiProvider` wrapper and finds no counter. Nothing else is covered.
- **Grace-window UI** — `graceMinutes` is per-reminder and configurable in the DB and over sync, but no screen exposes it yet, so every reminder uses the 60-minute default. The reminder settings screen preserves a non-default value across saves.
- **Notification deep-linking** — tapping a reminder logs the payload instead of navigating to the dose.
- **Pull coverage** — medications and reminders are never pulled during an ordinary sync, so a worker's schedule edit does not reach an already-activated patient device until that gap is closed.

### Empty stubs (0 bytes)

These files exist and are imported nowhere; they are placeholders for planned work:

`core/security/encryption_service.dart` · `core/sms/sms_fallback_service.dart` · `core/network/api_client.dart` · `core/utils/date_utils.dart` · `features/patient/domain/patient_model.dart` · `features/patient/domain/adherence_logs_model.dart` · `features/reminders/domain/reminder_model.dart` · `features/dashboard/widgets/clinic_stats_chart.dart` · `features/dashboard/widgets/risk_overview_card.dart` · `features/patient/widgets/skreak_badge.dart`

### Dead code

- `lib/generated/` (`l10n.dart`, `intl/messages_*.dart`) is a legacy `intl`-package localisation setup, superseded by `lib/l10n/app_localizations.dart`. Nothing outside that directory references it.
- `features/reports/presentation/project_report_screen.dart` is not reachable from any route — it is a dev utility for generating the project report PDF (see `REPORT_GUIDE.md`).

## Getting started

### Prerequisites

- Flutter SDK with Dart ^3.9.2
- Android SDK 21+ for Android, Xcode 15+ for iOS

### Setup

```bash
flutter pub get

# Generate Drift ORM code — the app will not compile without this
dart run build_runner build --delete-conflicting-outputs

# Generate localization delegates from the ARB files
flutter gen-l10n

flutter run
```

### Builds

```bash
flutter build apk       # Android
flutter build ios       # iOS
flutter build web       # Web
flutter build macos     # macOS
flutter build windows   # Windows
flutter build linux     # Linux
```

## Development

### Code generation

After **any** change to a Drift table (`lib/core/database/tables/`) or DAO (`lib/core/database/daos/`), regenerate:

```bash
dart run build_runner build --delete-conflicting-outputs
# or, during active development:
dart run build_runner watch --delete-conflicting-outputs
```

After editing an ARB file in `lib/l10n/`:

```bash
flutter gen-l10n
```

### Analyze and test

```bash
flutter analyze   # clean except 3 avoid_print infos in tool/generate_report.dart
flutter test      # currently fails — see Status → Incomplete
```

### Troubleshooting

```bash
flutter clean && flutter pub get            # clean rebuild
cd ios && rm -rf Podfile.lock && pod install && cd ..   # iOS pod issues
```

## Architecture

### Layering rule

```
screen ──> repository ──> DAO ──> SQLite
```

Repositories are the only layer that touches DAOs, and screens only talk to repositories. Repositories receive `AppDatabase` by constructor injection. Nothing outside a repository calls a DAO directly — except `RiskEngine`, which takes `AdherenceLogsDao` and `PatientsDao` directly by design.

### Project structure

```
lib/
├── app/
│   ├── app.dart                 # Root widget, MaterialApp.router, locale wiring
│   ├── router.dart              # AppRoutes constants + AppRouter.routes + role guard
│   └── theme.dart               # Light/dark themes
├── core/
│   ├── database/                # AppDatabase (schema v5), 4 DAOs, 4 table definitions
│   ├── network/                 # ConnectivityService (api_client.dart is an empty stub)
│   ├── notifications/           # NotificationService, TimezoneHelper
│   ├── security/                # AuthService — PIN hashing, session + worker cache
│   ├── sync/                    # SyncService, ConflictResolver
│   ├── sms/                     # empty stub
│   └── utils/                   # constants.dart, report_generator.dart (1382 lines)
├── features/                    # see below
├── providers/                   # SessionProvider, LocaleProvider
├── l10n/                        # app_en.arb, app_zu.arb + generated delegates
├── generated/                   # legacy intl setup — unused
├── firebase_options.dart
└── main.dart                    # DI, session restore, sync + notification wiring
```

Each feature module under `lib/features/` uses up to four layers — `data/` (repositories), `domain/` (pure Dart models and logic), `presentation/` (screens), `widgets/` (feature-local widgets):

| Module | Contents |
|---|---|
| `auth/` | Language, login, registration code, PIN setup, worker registration |
| `patient/` | Home, medication detail, adherence calendar, risk level |
| `dashboard/` | Worker dashboard, patient list |
| `patient_management/` | Register patient, medication schedule, patient detail, follow-up |
| `reminders/` | Reminder settings |
| `reports/` | Report screen, export service, project report generator |
| `risk_assessment/` | `RiskEngine`, `RiskResult` |
| `caregiver/` | Caregiver linking |

### Routes

| Route | Name | Screen |
|---|---|---|
| `/` | `language` | Language selection |
| `/login` | `login` | PIN login |
| `/registration-code` | `registrationCode` | Activation code entry |
| `/pin-setup` | `pinSetup` | PIN setup (patient ID via `extra`) |
| `/register-worker` | `workerRegistration` | Worker self-registration |
| `/patient/home` | `patientHome` | Patient home |
| `/patient/home/calendar` | `adherenceCalendar` | Adherence calendar |
| `/patient/home/risk` | `riskLevel` | Risk level |
| `/patient/home/reminders` | `reminderSettings` | Reminder settings |
| `/patient/home/medication/:id` | `medicationDetail` | Medication detail |
| `/worker/dashboard` | `dashboard` | Clinic dashboard |
| `/worker/patients` | `patientList` | Patient list |
| `/worker/patients/register` | `registerPatient` | Register patient |
| `/worker/patients/:id` | `patientDetail` | Patient detail |
| `/worker/patients/:id/schedule` | `medicationSchedule` | Medication schedule |
| `/worker/patients/:id/follow-up` | `followUp` | Follow-up (mock UI) |
| `/worker/reports` | `reports` | Reports |
| `/caregiver/link` | `caregiverLink` | Caregiver linking |

Patient sub-routes are nested under `patientHome`, so their real paths are `/patient/home/*` — the flat `AppRoutes` constants (`/patient/calendar`) are the declared constants, not the resolved paths. Always navigate by **name**, never by path string.

### State management

`Provider`. Every global object is constructed in `main.dart` and injected via `MultiProvider` before `runApp`:

| Provider | Kind | Role |
|---|---|---|
| `AppDatabase` | value | The single SQLite instance |
| `ConnectivityService` | value | Connectivity stream |
| `SyncService` | value | Offline sync engine |
| `ClinicSyncController` | ChangeNotifier | Clinic-pull lifecycle and the sync state the worker screens render |
| `RiskEngine` | value | Risk calculator |
| `PatientRepository` | value | Patient + medication CRUD |
| `AdherenceRepository` | value | Dose logging, re-runs the risk engine |
| `DashboardRepository` | value | Clinic-wide aggregates |
| `AuthRepository` | value | Activation codes, PIN, worker registration |
| `PatientMgmtRepository` | value | Registration, schedule management, patient deletion |
| `ReportRepository` | value | Report row aggregation |
| `ReminderRepository` | value | Reminder CRUD |
| `CaregiverRepository` | value | Caregiver linking |
| `SessionProvider` | `ChangeNotifier` | Current patient/worker identity and role |
| `LocaleProvider` | `ChangeNotifier` | App locale |

Screens read these with `context.read<T>()` for one-off reads and `context.watch<T>()` to rebuild on change.

`SessionProvider` holds either a patient ID (`int`) or a worker ID (`String`) plus the worker's clinic and full name, and exposes `isAuthenticated` / `isPatient` / `isWorker`. At startup `main.dart` calls `AuthService.loadSession()`; a patient session is restored only after confirming the patient still exists in the local DB (a cleared DB discards the stale session file), while a worker session is trusted from the file because worker records live in Firestore.

## Database

Drift ORM over SQLite, one `AppDatabase` instance. Foreign keys and WAL mode are enabled in `beforeOpen`.

| Table | Purpose |
|---|---|
| `patients` | Profile, demographics, PIN hash, activation state, caregiver link, clinic, risk summary |
| `medications` | One row per prescription — dosage, frequency, date range, optional stock tracking |
| `reminders` | Per-medication scheduled times, grace window, active days, delivery channel, notification ID |
| `adherence_logs` | One row per dose event — status, scheduled/taken times, minutes late, note |
| `pending_deletions` | Queue of deleted patients whose Firestore documents still need removing |

### Conventions

- Dates are ISO 8601 strings (`yyyy-MM-dd`) in text columns; timestamps are `DateTime` columns that Drift encodes.
- `isSynced = false` marks a row that has not reached the backend; `SyncService` builds its upload queue from these.
- `remoteId` is the row's Firestore document ID, and the only identity that means anything on another device. Null until the row is first pushed or matched against an incoming document.
- Prefer `setMedicationActive(false)` over hard-deleting a medication, to preserve adherence history.
- Dose statuses are plain strings — `'taken'`, `'missed'`, `'skipped'`, `'late'` (constants in `constants.dart`). `'missed'` is written only by the auto-mark pass, and no screen writes `'skipped'` any more; see [Dose windows](#dose-windows).
- `AdherenceLogsDao.insertLog` uses `InsertMode.insertOrIgnore` against the unique key `(patientId, medicationId, scheduledAt)`, so double-taps and sync replays cannot create duplicates.
- Deleting a patient cascades to their medications, reminders, and logs.
- Use `db.runInTransaction(...)` when two or more tables must change together.

### Schema versions

Current `schemaVersion` is **7**. The migration chain in `app_database.dart`:

| Version | Change |
|---|---|
| v1 | Initial schema — `patients`, `medications`, `reminders`, `adherence_logs` |
| v2 | `patients`: `activationCode`, `isActivated`, `activatedAt`, `conditions` |
| v3 | `patients`: `riskScore`, `adherencePercentage30Days`, `takenDoses30Days`, `missedDoses30Days`, `lastAdherenceLogAt` |
| v4 | `patients`: `clinicName` (clinic-level filtering) |
| v5 | `patients`: `caregiverRelationship` |
| v6 | `reminders`: `graceMinutes` (per-dose grace window, default 60) |
| v7 | new table `pending_deletions` (patient deletions awaiting remote cleanup) |
| v8 | `remote_id` on `patients`, `medications`, `reminders`, `adherence_logs` (stable cross-device identity) |

Any new table or column means bumping `schemaVersion`, adding an `onUpgrade` branch, and re-running `build_runner`.

## Firebase

Firebase is active — `kFirebaseConfigured = true` in `lib/core/utils/constants.dart`, with live config in `lib/firebase_options.dart`. Setting that flag to `false` puts the app in offline-only mode: no Firestore reads or writes, and `SyncService.sync()` returns `SyncResult.notConfigured()` immediately.

Collections (names in `constants.dart`):

| Collection | Contents |
|---|---|
| `patients` | Patient documents, keyed by local ID |
| `medications` | Medication documents |
| `reminders` | Reminder documents |
| `adherence_logs` | Dose event documents |
| `activation_codes` | One document per code (doc ID = the code) for O(1) lookup |
| `workers` | Healthcare worker accounts (doc ID = Firestore auto-ID) |

To point the app at a different Firebase project:

```bash
dart pub global activate flutterfire_cli
flutterfire configure
# then replace lib/firebase_options.dart with the generated file
```

## Localization

ARB sources live in `lib/l10n/`; `l10n.yaml` sets `app_en.arb` as the template and outputs `app_localizations.dart`. Access strings with `AppLocalizations.of(context)!`. `LocaleProvider` drives language switching at runtime, and `localeResolutionCallback` in `app.dart` falls back to English for any unsupported locale.

| Locale | ARB | Keys | State |
|---|---|---|---|
| English (`en`) | `app_en.arb` | 368 | Template, complete |
| isiZulu (`zu`) | `app_zu.arb` | 304 | Partial — untranslated keys fall back to English |
| isiXhosa (`xh`) | — | 0 | **Declared in `supportedLocales` but has no ARB file**; selecting it yields English |

Adding Xhosa means creating `lib/l10n/app_xh.arb` and running `flutter gen-l10n`.

## Reports

`lib/core/utils/report_generator.dart` and `features/reports/` build PDFs with the `pdf` package and share them via `share_plus`. `ReportScreen` supports per-patient and clinic-wide modes, exporting as PDF or CSV. `ReportRepository` aggregates adherence logs into date × medication rows.

Separately, `tool/generate_report.dart` generates an 8-page project report PDF from the command line — see `REPORT_GUIDE.md`.

## Security notes

Known limitations, all documented in-code, that should be addressed before handling real patient data:

- **PIN hashing is SHA-256, unsalted.** Acceptable for a device-local 4-digit PIN where the hash never leaves the device, but a 4-digit space is trivially brute-forced from a leaked hash. Move to bcrypt or Argon2 with a per-user salt.
- **Patient PIN hashes are written to Firestore** by `AuthRepository.setupPin`, to support account recovery on a replacement device. `SyncService` excludes them, but the auth path does not.
- **Login matches on PIN hash alone.** Safe for the single-user local DB; on Firestore, two patients sharing a 4-digit PIN would collide. Production recovery should pair the PIN with a second factor — registration code or a phone OTP.
- **No encryption at rest.** `encryption_service.dart` is an empty stub; the SQLite file is unencrypted.

## Tech stack

| Concern | Choice |
|---|---|
| Framework | Flutter, Dart ^3.9.2 |
| State | `provider` ^6.1.2 |
| Database | `drift` ^2.21.0 + `drift_flutter`, `sqlite3_flutter_libs` |
| Routing | `go_router` ^14.0.0 |
| Cloud | `firebase_core` ^3.15.2, `cloud_firestore` ^5.4.4 |
| Connectivity | `connectivity_plus` ^6.0.5 |
| Notifications | `flutter_local_notifications` ^18.0.0, `timezone` ^0.9.4 |
| Localization | `flutter_localizations`, `intl` ^0.20.2 |
| Export | `pdf` ^3.10.8, `share_plus` ^10.1.4 |
| Hashing | `crypto` ^3.0.3 |
| Paths | `path_provider` ^2.1.3 |
| Lints / codegen | `flutter_lints` ^6.0.0, `build_runner` ^2.4.13, `drift_dev` ^2.21.0 |

## Contributing

1. Create a feature branch.
2. Keep the layering rule — screens call repositories, repositories call DAOs.
3. Re-run `build_runner` after any table or DAO change, and `flutter gen-l10n` after any ARB change.
4. Ensure `flutter analyze` stays clean.
5. Push and open a pull request.

## License

Proprietary and confidential.
