import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables/patients_table.dart';

part 'patients_dao.g.dart';

/// Data Access Object for the patients table.
/// All patient reads and writes go through here — no raw SQL elsewhere.
/// Injected into patient_repository.dart and auth_repository.dart.
@DriftAccessor(tables: [Patients])
class PatientsDao extends DatabaseAccessor<AppDatabase>
    with _$PatientsDaoMixin {
  PatientsDao(super.db);

  // ─── CREATE ───────────────────────────────────────────────────────────────

  /// Insert a new patient. Returns the auto-generated id.
  Future<int> insertPatient(PatientsCompanion entry) =>
      into(patients).insert(entry);

  // ─── READ ─────────────────────────────────────────────────────────────────

  /// Fetch a single patient by id.
  /// Returns null if no patient with that id exists.
  Future<Patient?> getPatientById(int id) =>
      (select(patients)..where((p) => p.id.equals(id))).getSingleOrNull();

  /// Fetch a patient by their clinic registration code.
  /// Used during login to look up the account from the onboarding code.
  Future<Patient?> getPatientByRegistrationCode(String code) =>
      (select(patients)..where((p) => p.registrationCode.equals(code)))
          .getSingleOrNull();

  /// Fetch a patient by their 5-digit activation code.
  /// Used by auth_repository when a patient enters their activation code.
  Future<Patient?> getPatientByActivationCode(String code) =>
      (select(patients)..where((p) => p.activationCode.equals(code)))
          .getSingleOrNull();

  /// Watch a single patient row — emits a new value whenever the row changes.
  /// Used by home_screen.dart to reactively update the UI.
  Stream<Patient?> watchPatientById(int id) =>
      (select(patients)..where((p) => p.id.equals(id))).watchSingleOrNull();

  /// Fetch all patients — used by the healthcare worker patient_list_screen.dart.
  Future<List<Patient>> getAllPatients() => select(patients).get();

  /// Watch all patients — live stream for patient_list_screen.dart.
  Stream<List<Patient>> watchAllPatients() => select(patients).watch();

  /// Fetch all patients filtered by risk level ('low' | 'medium' | 'high').
  /// Used by dashboard_screen.dart risk overview card.
  Future<List<Patient>> getPatientsByRiskLevel(String riskLevel) =>
      (select(patients)..where((p) => p.riskLevel.equals(riskLevel))).get();

  /// Watch patients filtered by risk level — live stream for dashboard widgets.
  Stream<List<Patient>> watchPatientsByRiskLevel(String riskLevel) =>
      (select(patients)..where((p) => p.riskLevel.equals(riskLevel))).watch();

  /// Search patients by name — case-insensitive partial match.
  /// Powers the search bar in patient_list_screen.dart.
  Future<List<Patient>> searchPatients(String query) => (select(patients)
    ..where((p) => p.fullName.lower().like('%${query.toLowerCase()}%')))
      .get();

  /// Fetch patients belonging to a specific clinic.
  Future<List<Patient>> getPatientsByClinic(String clinicName) =>
      (select(patients)..where((p) => p.clinicName.equals(clinicName))).get();

  /// Watch patients belonging to a specific clinic — live stream for clinic-filtered views.
  Stream<List<Patient>> watchPatientsByClinic(String clinicName) =>
      (select(patients)..where((p) => p.clinicName.equals(clinicName))).watch();

  /// Whether a patient row falls inside the given worker's clinic.
  ///
  /// Deliberately more forgiving than [getPatientsByClinic]:
  ///   • the comparison is trimmed and case-insensitive, so "Mbombela Clinic"
  ///     and "mbombela clinic " are the same clinic;
  ///   • patients with no clinic recorded are included. `clinic_name` only
  ///     arrived in schema v4 and stays null whenever the registering worker
  ///     has no clinic set, so an exact match silently hides patients that do
  ///     belong to this caseload.
  ///
  /// A patient stamped with a *different* clinic is still excluded, so
  /// clinic-level separation survives.
  Expression<bool> _inClinic($PatientsTable p, String clinicName) {
    final needle = clinicName.trim().toLowerCase();
    return p.clinicName.isNull() |
        p.clinicName.trim().equals('') |
        p.clinicName.lower().trim().equals(needle);
  }

  /// Fetch the patients a worker at [clinicName] should see.
  Future<List<Patient>> getPatientsForClinic(String clinicName) =>
      (select(patients)..where((p) => _inClinic(p, clinicName))).get();

  /// Watch the patients a worker at [clinicName] should see — live stream
  /// behind the worker patient list and dashboard.
  Stream<List<Patient>> watchPatientsForClinic(String clinicName) =>
      (select(patients)..where((p) => _inClinic(p, clinicName))).watch();

  /// Fetch a patient by their Firestore document id.
  ///
  /// This is the identity SyncService matches on when a document arrives from
  /// another device, since local ids are not comparable across devices.
  Future<Patient?> getPatientByRemoteId(String remoteId) =>
      (select(patients)..where((p) => p.remoteId.equals(remoteId)))
          .getSingleOrNull();

  /// Fetch all patients that have not yet been synced to the backend.
  /// Called by sync_service.dart when connectivity is restored.
  Future<List<Patient>> getUnsyncedPatients() =>
      (select(patients)..where((p) => p.isSynced.equals(false))).get();

  // ─── UPDATE ───────────────────────────────────────────────────────────────

  /// Replace all fields on a patient row with new values.
  Future<bool> updatePatient(Patient patient) =>
      update(patients).replace(patient);

  /// Partial update — only touches the columns provided in the companion.
  /// Use this to update a single field without fetching the full row first.
  /// e.g. updatePatientFields(id, PatientsCompanion(riskLevel: Value('high')))
  Future<int> updatePatientFields(int id, PatientsCompanion fields) =>
      (update(patients)..where((p) => p.id.equals(id))).write(fields);

  /// Record the Firestore document id for a patient.
  ///
  /// Deliberately leaves `updatedAt` alone: learning a row's remote id is
  /// bookkeeping, not an edit, and bumping the timestamp would make the row
  /// look newer than the document it was just matched against.
  Future<int> setRemoteId(int id, String remoteId) =>
      (update(patients)..where((p) => p.id.equals(id)))
          .write(PatientsCompanion(remoteId: Value(remoteId)));

  /// Mark a patient as synced after a successful backend upload.
  Future<int> markAsSynced(int id) => updatePatientFields(
    id,
    PatientsCompanion(
      isSynced: const Value(true),
      updatedAt: Value(DateTime.now()),
    ),
  );

  /// Update the patient's risk level — called by risk_engine.dart.
  Future<int> updateRiskLevel(int id, String riskLevel) => updatePatientFields(
    id,
    PatientsCompanion(
      riskLevel: Value(riskLevel),
      updatedAt: Value(DateTime.now()),
    ),
  );

  /// Persist the full risk summary computed by RiskEngine.
  /// Updates riskLevel, riskScore, adherence stats, and marks the patient
  /// as unsynced so SyncService will push the updated summary to Firestore.
  Future<int> updateRiskSummary(
    int id, {
    required String riskLevel,
    required int riskScore,
    required double adherencePercentage30Days,
    required int takenDoses30Days,
    required int missedDoses30Days,
    required DateTime? lastAdherenceLogAt,
  }) =>
      updatePatientFields(
        id,
        PatientsCompanion(
          riskLevel: Value(riskLevel),
          riskScore: Value(riskScore),
          adherencePercentage30Days: Value(adherencePercentage30Days),
          takenDoses30Days: Value(takenDoses30Days),
          missedDoses30Days: Value(missedDoses30Days),
          lastAdherenceLogAt: Value(lastAdherenceLogAt),
          isSynced: const Value(false),
          updatedAt: Value(DateTime.now()),
        ),
      );

  /// Update the patient's PIN hash — called by auth_service.dart on PIN change.
  Future<int> updatePinHash(int id, String pinHash) => updatePatientFields(
    id,
    PatientsCompanion(
      pinHash: Value(pinHash),
      updatedAt: Value(DateTime.now()),
    ),
  );

  /// Mark a patient as activated — called by auth_repository after PIN setup.
  Future<int> markAsActivated(int id) => updatePatientFields(
    id,
    PatientsCompanion(
      isActivated: const Value(true),
      activatedAt: Value(DateTime.now()),
      updatedAt: Value(DateTime.now()),
    ),
  );

  /// Link or update the caregiver phone number — called by caregiver_link_screen.dart.
  Future<int> updateCaregiverPhone(int id, String? phone) =>
      updatePatientFields(
        id,
        PatientsCompanion(
          caregiverPhone: Value(phone),
          updatedAt: Value(DateTime.now()),
        ),
      );

  /// Update both caregiver phone and relationship in a single write.
  Future<int> updateCaregiverInfo(
    int id, {
    required String? phone,
    required String? relationship,
  }) =>
      updatePatientFields(
        id,
        PatientsCompanion(
          caregiverPhone: Value(phone),
          caregiverRelationship: Value(relationship),
          isSynced: const Value(false),
          updatedAt: Value(DateTime.now()),
        ),
      );

  // ─── DELETE ───────────────────────────────────────────────────────────────

  /// Hard delete a patient by id.
  /// Cascade rules in medications, reminders, and adherence_logs
  /// will automatically remove all related rows.
  Future<int> deletePatient(int id) =>
      (delete(patients)..where((p) => p.id.equals(id))).go();
}