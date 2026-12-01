import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:powersync/powersync.dart' show PowerSyncDatabase;
import 'package:powersync/sqlite_async.dart' show SqliteWriteContext;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import '../core/dues_math.dart';
import '../core/geo.dart';
import '../data/powersync_schema.dart';
import '../models/models.dart';
import 'review_flags.dart';
import '../core/ph_time.dart';

/// Data access for the app. Reads and writes go to the local PowerSync database, which syncs
/// with Supabase in the background; only auth, storage uploads and the audit log view talk to
/// Supabase directly.
class SupabaseService {
  SupabaseService(this.db);

  final PowerSyncDatabase db;
  final SupabaseClient client = Supabase.instance.client;
  static const uuid = Uuid();

  // Authentication Getters
  User? get currentAuthUser => client.auth.currentUser;
  Session? get currentSession => client.auth.currentSession;

  // ==========================================
  // Auto Activity Logger
  // ==========================================
  Future<void> logActivity({
    required String action,
    required String entityType,
    String? entityId,
    Map<String, dynamic>? details,
  }) async {
    try {
      await db.writeTransaction(
        (tx) => _log(tx, action: action, entityType: entityType, entityId: entityId, details: details),
      );
    } catch (_) {
      // Activity logging is designed to fail non-blockingly
    }
  }

  /// Records an activity log row inside the caller's transaction, so the log and the change sync together.
  Future<void> _log(
    SqliteWriteContext tx, {
    required String action,
    required String entityType,
    String? entityId,
    Map<String, dynamic>? details,
  }) async {
    final user = currentAuthUser;
    await _insert(tx, 'activity_logs', {
      'id': uuid.v4(),
      'user_id': user?.id,
      'user_name': user?.email ?? 'System Admin',
      'action': action,
      'entity_type': entityType,
      'entity_id': entityId,
      'details': details != null ? jsonEncode(details) : null,
      'created_at': toPhIso(phNow()),
    });
  }

  // ==========================================
  // Local SQL helpers
  // ==========================================
  static String _now() => toPhIso(phNow());

  /// SQLite has no booleans or arrays: store bools as 0/1 and lists/maps as JSON text.
  static Object? _sqlValue(Object? v) {
    if (v is bool) return v ? 1 : 0;
    if (v is List || v is Map) return jsonEncode(v);
    return v;
  }

  /// Escapes LIKE wildcards in user input; pair with `ESCAPE '\'`.
  static String _escapeLike(String v) => v.trim().replaceAll(r'\', r'\\').replaceAll('%', r'\%').replaceAll('_', r'\_');

  static Future<void> _insert(SqliteWriteContext tx, String table, Map<String, dynamic> row) async {
    final cols = row.keys.toList();
    await tx.execute(
      'INSERT INTO $table (${cols.join(', ')}) VALUES (${List.filled(cols.length, '?').join(', ')})',
      [for (final c in cols) _sqlValue(row[c])],
    );
  }

  static Future<void> _update(SqliteWriteContext tx, String table, String id, Map<String, dynamic> changes) async {
    final cols = changes.keys.where((c) => c != 'id').toList();
    await tx.execute(
      'UPDATE $table SET ${cols.map((c) => '$c = ?').join(', ')} WHERE id = ?',
      [for (final c in cols) _sqlValue(changes[c]), id],
    );
  }

  Future<Map<String, dynamic>?> _getRow(String table, String id) async {
    final row = await db.getOptional('SELECT * FROM $table WHERE id = ?', [id]);
    return row == null ? null : Map<String, dynamic>.from(row);
  }

  Future<List<Map<String, dynamic>>> _rows(String sql, [List<Object?> params = const []]) async {
    final rs = await db.getAll(sql, params);
    return rs.map((r) => Map<String, dynamic>.from(r)).toList();
  }

  static String _whereSql(List<String> where) => where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}';

  // ==========================================
  // Storage Upload Operations (online only)
  // ==========================================
  Future<String?> uploadStorageFile({
    required String bucket,
    required String path,
    required Uint8List bytes,
    required String contentType,
  }) async {
    try {
      await client.storage.from(bucket).uploadBinary(
            path,
            bytes,
            fileOptions: FileOptions(
              contentType: contentType,
              upsert: true,
            ),
          );
      final publicUrl = client.storage.from(bucket).getPublicUrl(path);
      return publicUrl;
    } catch (e) {
      // In case bucket is private or storage error, return null safely
      return null;
    }
  }

  /// Uploads a member photo, already compressed to JPEG (see compressPhoto), and returns its
  /// public URL. Throws when the upload fails, so the caller doesn't save the member without it.
  Future<String> uploadProfilePicture({
    required String memberId,
    required Uint8List bytes,
  }) async {
    final path = 'avatars/$memberId-${DateTime.now().millisecondsSinceEpoch}.jpg';
    try {
      await client.storage.from('profile-pictures').uploadBinary(
            path,
            bytes,
            // Each path is new (member id + timestamp), so no upsert: that would also need read and update rights.
            fileOptions: const FileOptions(contentType: 'image/jpeg'),
          );
    } on StorageException catch (e) {
      throw Exception('the photo could not be uploaded (${e.message})');
    } catch (_) {
      throw Exception('the photo could not be uploaded. Uploading a photo needs an internet connection');
    }
    final url = client.storage.from('profile-pictures').getPublicUrl(path);
    await logActivity(
      action: 'UPLOAD_AVATAR',
      entityType: 'FamilyMember',
      entityId: memberId,
      details: {'path': path, 'url': url},
    );
    return url;
  }

  Future<String?> uploadHousePicture({
    required String householdId,
    required Uint8List bytes,
    String extension = 'jpg',
  }) async {
    final fileName = '$householdId-${DateTime.now().millisecondsSinceEpoch}.$extension';
    final path = 'houses/$fileName';
    final url = await uploadStorageFile(
      bucket: 'house-pictures',
      path: path,
      bytes: bytes,
      contentType: 'image/$extension',
    );
    if (url != null) {
      await logActivity(
        action: 'UPLOAD_HOUSE_PIC',
        entityType: 'Household',
        entityId: householdId,
        details: {'path': path, 'url': url},
      );
    }
    return url;
  }

  /// Bucket for blocklist evidence photos (policies in supabase/migrations/20261201000000_voter_blocklist.sql).
  static const blocklistPhotoBucket = 'blocklist-images';

  /// Uploads a blocklist evidence photo, already compressed to JPEG (see compressPhoto), and returns
  /// its storage path. Throws when the upload fails, so the caller doesn't blocklist without it.
  Future<String> uploadBlocklistPhoto({required String voterId, required Uint8List bytes}) async {
    // Same layout as the old web system's photos: one folder per voter.
    final path = '$voterId/${DateTime.now().millisecondsSinceEpoch}.jpg';
    try {
      await client.storage
          .from(blocklistPhotoBucket)
          .uploadBinary(path, bytes, fileOptions: const FileOptions(contentType: 'image/jpeg'));
    } on StorageException catch (e) {
      throw Exception('the photo could not be uploaded (${e.message})');
    } catch (_) {
      throw Exception('the photo could not be uploaded. Uploading a photo needs an internet connection');
    }
    return path;
  }

  /// Short-lived URL for a blocklist evidence photo; works whether the bucket is public or private.
  /// Needs a connection.
  Future<String> blocklistPhotoUrl(String path) =>
      client.storage.from(blocklistPhotoBucket).createSignedUrl(path, 3600);

  // ==========================================
  // Households CRUD
  // ==========================================
  Future<List<Household>> getHouseholds({
    String? query,
    String? lgu,
    String? barangay,
    String? purok,
    bool archived = false,
    int page = 0,
    int pageSize = 50,
  }) async {
    final result = await getHouseholdsWithCount(
        query: query, lgu: lgu, barangay: barangay, purok: purok, archived: archived, page: page, pageSize: pageSize);
    return result.households;
  }

  /// Filtered page of households plus the total number of rows matching the filters.
  Future<({List<Household> households, int matchCount})> getHouseholdsWithCount({
    String? query,
    String? lgu,
    String? barangay,
    String? purok,
    bool archived = false,
    int page = 0,
    int pageSize = 50,
  }) async {
    try {
      final where = <String>['COALESCE(is_archived, 0) = ?'];
      final params = <Object?>[archived ? 1 : 0];
      if (lgu != null && lgu.isNotEmpty && lgu != 'All') {
        where.add('UPPER(TRIM(lgu)) = ?');
        params.add(lgu.trim().toUpperCase());
      }
      if (barangay != null && barangay.isNotEmpty && barangay != 'All') {
        where.add('UPPER(TRIM(barangay)) = ?');
        params.add(barangay.trim().toUpperCase());
      }
      if (purok != null && purok.isNotEmpty && purok != 'All') {
        where.add('UPPER(TRIM(purok)) = ?');
        params.add(purok.trim().toUpperCase());
      }
      if (query != null && query.trim().isNotEmpty) {
        where.add(r"household_name LIKE ? ESCAPE '\'");
        params.add('%${_escapeLike(query)}%');
      }
      final whereSql = _whereSql(where);
      final rows = await _rows(
        'SELECT * FROM households $whereSql ORDER BY created_date DESC LIMIT ? OFFSET ?',
        [...params, pageSize, page * pageSize],
      );
      final count = await db.get('SELECT COUNT(*) AS n FROM households $whereSql', params);
      return (households: rows.map(Household.fromJson).toList(), matchCount: count['n'] as int);
    } catch (e) {
      return (households: <Household>[], matchCount: 0);
    }
  }

  Future<Household?> getHouseholdById(String id) async {
    try {
      final row = await _getRow('households', id);
      return row == null ? null : Household.fromJson(row);
    } catch (e) {
      return null;
    }
  }

  // Names are stored upper case; older mixed-case rows convert the next time they are saved.
  static const _memberNameKeys = ['firstname', 'middlename', 'lastname', 'extension'];
  static const _householdNameKeys = ['household_name'];

  /// New rows are credited to the signed-in encoder (by email, like dues and the activity log),
  /// whatever the form passed in. The session is kept on the device, so this works offline too.
  Map<String, dynamic> _stampCreator(Map<String, dynamic> json) {
    final email = currentAuthUser?.email;
    if (email != null && email.isNotEmpty) json['created_by'] = email;
    return json;
  }

  Map<String, dynamic> _upperNames(Map<String, dynamic> json, List<String> keys) {
    for (final k in keys) {
      final v = json[k];
      if (v is String) json[k] = v.trim().toUpperCase();
    }
    return json;
  }

  Future<Household> createHousehold(Household item) async {
    await db.writeTransaction((tx) async {
      await _insert(tx, 'households', _stampCreator(_upperNames(item.toJson(), _householdNameKeys)));
      await _log(
        tx,
        action: 'CREATE',
        entityType: 'Household',
        entityId: item.id,
        details: {'household_name': item.householdName, 'barangay': item.barangay},
      );
    });
    return Household.fromJson((await _getRow('households', item.id))!);
  }

  Future<Household> updateHousehold(Household item) async {
    final payload = _upperNames(item.toJson(), _householdNameKeys);
    payload['updated_date'] = _now();
    await db.writeTransaction((tx) async {
      await _update(tx, 'households', item.id, payload);
      // Members share their household's location, so carry an address change over to them
      final address = [payload['lgu'], payload['barangay'], payload['purok'], payload['purok_id']];
      final moved = await tx.getAll(
        'SELECT id FROM family_members WHERE household_id = ? AND ('
        "COALESCE(lgu, '') != COALESCE(?, '') OR COALESCE(barangay, '') != COALESCE(?, '') OR "
        "COALESCE(purok, '') != COALESCE(?, '') OR COALESCE(purok_id, '') != COALESCE(?, ''))",
        [item.id, ...address],
      );
      for (final m in moved) {
        await _update(tx, 'family_members', m['id'] as String, {
          'lgu': payload['lgu'],
          'barangay': payload['barangay'],
          'purok': payload['purok'],
          'purok_id': payload['purok_id'],
          'updated_date': payload['updated_date'],
        });
      }
      await _log(
        tx,
        action: 'UPDATE',
        entityType: 'Household',
        entityId: item.id,
        details: {
          'household_name': item.householdName,
          'status': item.status,
          if (moved.isNotEmpty) 'members_relocated': moved.length,
        },
      );
    });
    return Household.fromJson((await _getRow('households', item.id))!);
  }

  /// Archives (or restores) [household] together with every member in it.
  Future<void> setHouseholdArchived(Household household, bool archived) async {
    await db.writeTransaction((tx) async {
      final now = _now();
      await _update(tx, 'households', household.id, {'is_archived': archived, 'updated_date': now});
      final members = await tx.getAll(
        'SELECT id FROM family_members WHERE household_id = ? AND COALESCE(is_archived, 0) != ?',
        [household.id, archived ? 1 : 0],
      );
      for (final m in members) {
        await _update(tx, 'family_members', m['id'] as String, {'is_archived': archived, 'updated_date': now});
      }
      await _log(
        tx,
        action: archived ? 'ARCHIVE' : 'UNARCHIVE',
        entityType: 'Household',
        entityId: household.id,
        details: {'household_name': household.householdName, 'members': members.length},
      );
    });
  }

  /// Dues payments (voided ones included) recorded for [householdId] or any of its members.
  /// A household with payments can't be deleted: its receipts would lose their member.
  Future<int> countHouseholdPayments(String householdId) async {
    final row = await db.get(
      'SELECT COUNT(*) AS n FROM dues_payments WHERE household_id = ? '
      'OR member_id IN (SELECT id FROM family_members WHERE household_id = ?)',
      [householdId, householdId],
    );
    return row['n'] as int;
  }

  /// Dues payments (voided ones included) recorded for one member. Supabase deletes them with the
  /// member, so a member with payments must not be deleted.
  Future<int> countMemberPayments(String memberId) async {
    final row = await db.get('SELECT COUNT(*) AS n FROM dues_payments WHERE member_id = ?', [memberId]);
    return row['n'] as int;
  }

  /// Deletes [household] together with all its members (archived ones included), e.g. a household
  /// encoded twice. Refuses (StateError) when it has dues payments, so no receipt is orphaned.
  Future<void> deleteHouseholdWithMembers(Household household) async {
    await db.writeTransaction((tx) async {
      final payments = (await tx.get(
        'SELECT COUNT(*) AS n FROM dues_payments WHERE household_id = ? '
        'OR member_id IN (SELECT id FROM family_members WHERE household_id = ?)',
        [household.id, household.id],
      ))['n'] as int;
      if (payments > 0) {
        throw StateError('${household.householdName} has $payments dues payment(s). '
            'Move them to the right member on the Dues page first.');
      }
      final members = await tx.getAll(
        'SELECT id, lastname, firstname, middlename FROM family_members WHERE household_id = ?',
        [household.id],
      );
      // Household first: Supabase deletes its members with it (family_members_household_id_fkey
      // cascades). Deleting the members first clears the household's leader link, which Supabase
      // refuses (fk_household_leader, 23503), and the whole delete was silently dropped.
      await tx.execute('DELETE FROM households WHERE id = ?', [household.id]);
      await tx.execute('DELETE FROM family_members WHERE household_id = ?', [household.id]);
      await _log(
        tx,
        action: 'DELETE',
        entityType: 'Household',
        entityId: household.id,
        details: {
          'name': household.householdName,
          'barangay': household.barangay,
          'deleted_members': [
            for (final m in members)
              {'id': m['id'], 'name': '${m['lastname']}, ${m['firstname']} ${m['middlename'] ?? ''}'.trim()},
          ],
        },
      );
    });
  }

  // ==========================================
  // Family Members CRUD
  // ==========================================
  Future<List<FamilyMember>> getMembers({
    String? query,
    String? lastName,
    String? firstName,
    String? middleName,
    String? lgu,
    String? barangay,
    String? purok,
    String? sector,
    String? listingStatus,
    bool? isCoopMember,
    String? householdId,
    int page = 0,
    int pageSize = 50,
  }) async {
    final result = await getMembersWithCount(
      query: query,
      lastName: lastName,
      firstName: firstName,
      middleName: middleName,
      lgu: lgu,
      barangay: barangay,
      purok: purok,
      sector: sector,
      listingStatus: listingStatus,
      isCoopMember: isCoopMember,
      householdId: householdId,
      page: page,
      pageSize: pageSize,
    );
    return result.members;
  }

  /// Filtered page of members plus the total number of rows matching the filters.
  Future<({List<FamilyMember> members, int matchCount})> getMembersWithCount({
    String? query,
    String? lastName,
    String? firstName,
    String? middleName,
    String? lgu,
    String? barangay,
    String? purok,
    String? sector,
    String? listingStatus,
    bool? isCoopMember,
    String? householdId,
    bool archived = false,
    int page = 0,
    int pageSize = 50,
  }) async {
    bool has(String? v) => v != null && v.trim().isNotEmpty && v != 'All';
    try {
      final where = <String>[];
      final params = <Object?>[];
      void eq(String col, Object? v) {
        where.add('$col = ?');
        params.add(v);
      }

      void startsWith(String col, String v) {
        where.add("$col LIKE ? ESCAPE '\\'");
        params.add('${_escapeLike(v)}%');
      }

      eq('COALESCE(is_archived, 0)', archived ? 1 : 0);
      if (has(householdId)) eq('household_id', householdId);
      if (has(lgu)) eq('lgu', lgu);
      if (has(barangay)) eq('barangay', barangay);
      if (has(purok)) eq('UPPER(TRIM(purok))', purok!.trim().toUpperCase());
      if (has(sector)) {
        // sector holds a comma list ("Student, PWD"); match the whole entry anywhere in it
        where.add("(', ' || sector || ',') LIKE ? ESCAPE '\\'");
        params.add('%, ${_escapeLike(sector!)},%');
      }
      if (has(listingStatus)) eq('listing_status', listingStatus);
      if (isCoopMember != null) eq('is_cooperative_member', isCoopMember ? 1 : 0);
      if (has(lastName)) startsWith('lastname', lastName!);
      if (has(firstName)) startsWith('firstname', firstName!);
      if (has(middleName)) startsWith('middlename', middleName!);
      if (has(query)) {
        final q = '%${_escapeLike(query!)}%';
        where.add(r"(firstname LIKE ? ESCAPE '\' OR lastname LIKE ? ESCAPE '\')");
        params.addAll([q, q]);
      }
      final whereSql = _whereSql(where);
      final rows = await _rows(
        'SELECT * FROM family_members $whereSql ORDER BY lastname, firstname LIMIT ? OFFSET ?',
        [...params, pageSize, page * pageSize],
      );
      final count = await db.get('SELECT COUNT(*) AS n FROM family_members $whereSql', params);
      return (members: rows.map(FamilyMember.fromJson).toList(), matchCount: count['n'] as int);
    } catch (e) {
      return (members: <FamilyMember>[], matchCount: 0);
    }
  }

  Future<int> countAllMembers({bool archived = false}) async {
    try {
      return (await db.get(
              'SELECT COUNT(*) AS n FROM family_members WHERE COALESCE(is_archived, 0) = ?', [archived ? 1 : 0]))['n']
          as int;
    } catch (e) {
      return 0;
    }
  }

  /// A new member in a barangay with a dues starting month gets it as their membership date (the
  /// 1st of that month). Supabase does the same on upload (`apply_barangay_start_month`); doing it
  /// here too shows the right month at once, offline included.
  Future<Map<String, dynamic>> _withBarangayStartMonth(SqliteWriteContext tx, Map<String, dynamic> row) async {
    final loc = await tx.getOptional(
      "SELECT dues_start_month FROM locations WHERE ${_n('lgu')} = ? AND ${_n('barangay')} = ? "
      "AND COALESCE(dues_start_month, '') != '' LIMIT 1",
      [row['lgu']?.toString().trim().toUpperCase() ?? '', row['barangay']?.toString().trim().toUpperCase() ?? ''],
    );
    final month = loc?['dues_start_month'] as String?;
    if (month == null || parseMonthKey(month) == null) return row;
    return {...row, 'membership_date': '$month-01'};
  }

  /// The dues starting month (`YYYY-MM`) of every barangay that has one, by `LGU|BARANGAY`.
  Future<Map<String, String>> getBarangayStartMonths() async {
    final rows = await _rows(
      "SELECT ${_n('lgu')} AS lgu, ${_n('barangay')} AS barangay, dues_start_month FROM locations "
      "WHERE COALESCE(dues_start_month, '') != ''",
    );
    return {for (final r in rows) '${r['lgu']}|${r['barangay']}': r['dues_start_month'] as String};
  }

  /// Sets (or clears, with null) a barangay's dues starting month. New members encoded there adopt it.
  Future<void> setLocationStartMonth(Location location, String? month) async {
    await db.writeTransaction((tx) async {
      await _update(tx, 'locations', location.id, {'dues_start_month': month});
      await _log(
        tx,
        action: 'SET_DUES_START_MONTH',
        entityType: 'Location',
        entityId: location.id,
        details: {'lgu': location.lgu, 'barangay': location.barangay, 'from': location.duesStartMonth, 'to': month},
      );
    });
  }

  Future<FamilyMember?> getMemberById(String id) async {
    final row = await _getRow('family_members', id);
    return row == null ? null : FamilyMember.fromJson(row);
  }

  // ==========================================
  // For Review page (lib/views/review_view.dart)
  // ==========================================

  /// Flagged households and members on this device (see review_flags.dart), cleared ones included.
  Future<List<ReviewItem>> getReviewItems() async {
    final results = await Future.wait([
      _rows('SELECT id, household_id, lastname, firstname, middlename, birth_date, lgu, barangay, purok, '
          'is_household_leader, created_date, created_by FROM family_members WHERE COALESCE(is_archived, 0) = 0'),
      _rows('SELECT id, household_name, lgu, barangay, purok, created_date, created_by FROM households '
          'WHERE COALESCE(is_archived, 0) = 0'),
      _rows('SELECT entity_type, entity_id, flag FROM review_dismissals'),
    ]);
    return detectReviewItems(members: results[0], households: results[1], dismissals: results[2]);
  }

  /// Active members of [householdId] as raw rows (for the household comparison dialog),
  /// leader first.
  /// [includeArchived] also lists archived members (e.g. to show everyone a delete removes).
  Future<List<Map<String, dynamic>>> getHouseholdMemberRows(String householdId, {bool includeArchived = false}) =>
      _rows(
        'SELECT * FROM family_members WHERE household_id = ? '
        '${includeArchived ? '' : 'AND COALESCE(is_archived, 0) = 0 '}'
        'ORDER BY COALESCE(is_household_leader, 0) DESC, lastname, firstname',
        [householdId],
      );

  /// Clears [item]'s current problems; a different problem found later shows it again.
  Future<void> clearReview(ReviewItem item, {String? note}) async {
    final open = item.openFlags;
    if (open.isEmpty) return;
    final trimmed = note?.trim();
    await db.writeTransaction((tx) async {
      for (final f in open) {
        await _insert(tx, 'review_dismissals', {
          'id': uuid.v4(),
          'entity_type': item.entityType,
          'entity_id': item.entityId,
          'flag': f.key,
          'note': trimmed == null || trimmed.isEmpty ? null : trimmed,
          'dismissed_by': currentAuthUser?.email,
          'created_at': _now(),
        });
      }
      await _log(
        tx,
        action: 'CLEAR_REVIEW',
        entityType: item.isHousehold ? 'Household' : 'FamilyMember',
        entityId: item.entityId,
        details: {'name': item.title, 'flags': [for (final f in open) f.key], if (trimmed?.isNotEmpty == true) 'note': trimmed},
      );
    });
  }

  /// Puts [item]'s cleared problems back on the For Review page.
  Future<void> restoreReview(ReviewItem item) async {
    final keys = [for (final f in item.flags) if (f.cleared) f.key];
    if (keys.isEmpty) return;
    await db.writeTransaction((tx) async {
      await tx.execute(
        'DELETE FROM review_dismissals WHERE entity_type = ? AND entity_id = ? '
        'AND flag IN (${List.filled(keys.length, '?').join(', ')})',
        [item.entityType, item.entityId, ...keys],
      );
      await _log(
        tx,
        action: 'RESTORE_REVIEW',
        entityType: item.isHousehold ? 'Household' : 'FamilyMember',
        entityId: item.entityId,
        details: {'name': item.title, 'flags': keys},
      );
    });
  }

  /// When a reviewer cleared [item]'s problems, by whom, and their note (the latest clearing).
  Future<({String? by, String? at, String? note})?> getReviewClearing(ReviewItem item) async {
    final row = await db.getOptional(
      'SELECT dismissed_by, created_at, note FROM review_dismissals WHERE entity_type = ? AND entity_id = ? '
      'ORDER BY created_at DESC LIMIT 1',
      [item.entityType, item.entityId],
    );
    if (row == null) return null;
    return (by: row['dismissed_by'] as String?, at: row['created_at'] as String?, note: row['note'] as String?);
  }

  /// A non-archived member of [householdId] with the same last and first name (and birth date,
  /// when both have one), used to stop the same person being added to a household twice.
  Future<FamilyMember?> findMemberInHousehold({
    required String householdId,
    required String lastname,
    required String firstname,
    DateTime? birthDate,
  }) async {
    final row = await db.getOptional(
      'SELECT * FROM family_members WHERE household_id = ? AND COALESCE(is_archived, 0) = 0 '
      'AND UPPER(TRIM(lastname)) = ? AND UPPER(TRIM(firstname)) = ? '
      'AND (? IS NULL OR birth_date IS NULL OR substr(birth_date, 1, 10) = ?) LIMIT 1',
      [
        householdId,
        lastname.trim().toUpperCase(),
        firstname.trim().toUpperCase(),
        birthDate == null ? null : _dateOnly(birthDate),
        birthDate == null ? null : _dateOnly(birthDate),
      ],
    );
    return row == null ? null : FamilyMember.fromJson(Map<String, dynamic>.from(row));
  }

  static String _dateOnly(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// Already-encoded active members of [lgu]/[barangay] who may be the same person as each of
  /// [people] (rows with lastname, firstname, middlename, birth_date): the member form's warning
  /// before saving someone new. Keyed by index into [people]; people with no match are left out.
  /// Each match carries its household's name as `household_name`.
  Future<Map<int, List<Map<String, dynamic>>>> findPossibleDuplicates({
    required String lgu,
    required String barangay,
    required List<Map<String, dynamic>> people,
  }) async {
    if (people.isEmpty) return {};
    final area = {'lgu': lgu, 'barangay': barangay};
    final rows = await _rows(
      'SELECT m.id, m.household_id, m.lastname, m.firstname, m.middlename, m.birth_date, m.lgu, m.barangay, '
      'm.created_date, m.created_by, h.household_name '
      'FROM family_members m LEFT JOIN households h ON h.id = m.household_id '
      'WHERE COALESCE(m.is_archived, 0) = 0 AND UPPER(TRIM(m.lgu)) = ? AND UPPER(TRIM(m.barangay)) = ?',
      [lgu.trim().toUpperCase(), barangay.trim().toUpperCase()],
    );
    final result = <int, List<Map<String, dynamic>>>{};
    for (final (i, p) in people.indexed) {
      final person = {...p, ...area};
      final matches = [for (final r in rows) if (possibleDuplicateMember(person, r)) r];
      if (matches.isNotEmpty) result[i] = matches;
    }
    return result;
  }

  Future<FamilyMember> createMember(FamilyMember member) async {
    await db.writeTransaction((tx) async {
      await _insert(tx, 'family_members',
          await _withBarangayStartMonth(tx, _stampCreator(_upperNames(member.toJson(), _memberNameKeys))));
      await _log(
        tx,
        action: 'CREATE',
        entityType: 'FamilyMember',
        entityId: member.id,
        details: {'name': member.fullName, 'barangay': member.barangay},
      );
    });
    return FamilyMember.fromJson((await _getRow('family_members', member.id))!);
  }

  Future<List<FamilyMember>> createFamilyMembersBulk(List<FamilyMember> members) async {
    if (members.isEmpty) return [];
    await db.writeTransaction((tx) async {
      for (final m in members) {
        await _insert(tx, 'family_members',
            await _withBarangayStartMonth(tx, _stampCreator(_upperNames(m.toJson(), _memberNameKeys))));
      }
      await _log(
        tx,
        action: 'CREATE_BULK',
        entityType: 'FamilyMember',
        details: {
          'count': members.length,
          'household_id': members.first.householdId,
          'barangay': members.first.barangay,
        },
      );
    });
    final ids = members.map((m) => m.id).toList();
    final rows = await _rows(
      'SELECT * FROM family_members WHERE id IN (${List.filled(ids.length, '?').join(', ')})',
      ids,
    );
    return rows.map(FamilyMember.fromJson).toList();
  }

  Future<FamilyMember> updateMember(FamilyMember member) async {
    final payload = _upperNames(member.toJson(), _memberNameKeys);
    payload['updated_date'] = _now();
    await db.writeTransaction((tx) async {
      await _update(tx, 'family_members', member.id, payload);
      await _log(
        tx,
        action: 'UPDATE',
        entityType: 'FamilyMember',
        entityId: member.id,
        details: {'name': member.fullName},
      );
    });
    return FamilyMember.fromJson((await _getRow('family_members', member.id))!);
  }

  /// Sets [religion] (null clears it) on every member of [householdId]. With [onlyBlank], members
  /// who already have a religion keep it. Returns how many members changed.
  Future<int> setHouseholdReligion(String householdId, String? religion, {bool onlyBlank = false}) async {
    var changed = 0;
    await db.writeTransaction((tx) async {
      final rows = await tx.getAll(
        'SELECT id, religion FROM family_members WHERE household_id = ?'
        "${onlyBlank ? " AND TRIM(COALESCE(religion, '')) = ''" : ''}",
        [householdId],
      );
      final now = _now();
      for (final r in rows) {
        if ((r['religion'] as String?) == religion) continue;
        await _update(tx, 'family_members', r['id'] as String, {'religion': religion, 'updated_date': now});
        changed++;
      }
      if (changed > 0) {
        await _log(
          tx,
          action: 'UPDATE',
          entityType: 'Household',
          entityId: householdId,
          details: {'religion': religion ?? '(cleared)', 'members': changed},
        );
      }
    });
    return changed;
  }

  /// Points [memberId]'s dues payments at [householdId], after the member moves there.
  Future<void> moveMemberDues(String memberId, String householdId) async {
    await db.execute('UPDATE dues_payments SET household_id = ? WHERE member_id = ?', [householdId, memberId]);
  }

  Future<int> countHouseholdMembers(String householdId) async {
    final row = await db.get('SELECT COUNT(*) AS n FROM family_members WHERE household_id = ?', [householdId]);
    return row['n'] as int;
  }

  /// Moves a member into another household as a regular (non-leader) member, taking on that
  /// household's address. The household they leave is deleted if nobody else is left in it.
  /// Returns whether the old household was deleted.
  Future<bool> transferMember({required String memberId, required String targetHouseholdId}) async {
    var deletedOld = false;
    await db.writeTransaction((tx) async {
      final member = await tx.getOptional('SELECT * FROM family_members WHERE id = ?', [memberId]);
      final target = await tx.getOptional('SELECT * FROM households WHERE id = ?', [targetHouseholdId]);
      if (member == null) throw StateError('Member not found');
      if (target == null) throw StateError('Target household not found');
      deletedOld = await _moveMember(tx, member, target, asLeader: false);
    });
    return deletedOld;
  }

  /// Moves a member out into a new household of their own, as its leader. The household is named
  /// "LASTNAME, FIRSTNAME MIDDLENAME FAMILY", keeps the member's barangay and purok, and is placed
  /// near the barangay center. Returns the new household and whether the old one was deleted.
  Future<({Household household, bool deletedOld})> transferMemberToNewHousehold(String memberId) async {
    final locations = await getLocations();
    final householdId = uuid.v4();
    var deletedOld = false;
    await db.writeTransaction((tx) async {
      final member = await tx.getOptional('SELECT * FROM family_members WHERE id = ?', [memberId]);
      if (member == null) throw StateError('Member not found');
      final lgu = member['lgu']?.toString() ?? '';
      final barangay = member['barangay']?.toString() ?? '';
      final center = barangayCenter(locations, lgu, barangay);
      final point = center == null ? null : jitterAround(center);
      final household = Household(
        id: householdId,
        householdName: Household.familyNameFor(
          lastname: member['lastname']?.toString() ?? '',
          firstname: member['firstname']?.toString() ?? '',
          middlename: member['middlename']?.toString(),
          suffix: member['extension']?.toString(),
        ),
        lgu: lgu,
        barangay: barangay,
        purok: member['purok']?.toString() ?? '',
        purokId: member['purok_id']?.toString(),
        householdLeaderId: memberId,
        totalMembers: 1,
        activeMembers: 1,
        status: 'active',
        latitude: point?.latitude,
        longitude: point?.longitude,
        createdDate: phNow(),
        updatedDate: phNow(),
        createdBy: currentAuthUser?.email ?? '',
      );
      await _insert(tx, 'households', _stampCreator(_upperNames(household.toJson(), _householdNameKeys)));
      await _log(
        tx,
        action: 'CREATE',
        entityType: 'Household',
        entityId: householdId,
        details: {'household_name': household.householdName, 'barangay': barangay, 'reason': 'member moved out'},
      );
      final target = await tx.get('SELECT * FROM households WHERE id = ?', [householdId]);
      deletedOld = await _moveMember(tx, member, target, asLeader: true);
    });
    return (household: Household.fromJson((await _getRow('households', householdId))!), deletedOld: deletedOld);
  }

  /// Shared by both transfers: points [member] at [target], takes on its address, carries their
  /// dues along, and deletes or un-leads the household they leave. Returns whether it was deleted.
  Future<bool> _moveMember(
    SqliteWriteContext tx,
    Map<String, dynamic> member,
    Map<String, dynamic> target, {
    required bool asLeader,
  }) async {
    final memberId = member['id'] as String;
    final targetHouseholdId = target['id'] as String;
    final oldId = member['household_id'] as String?;
    if (oldId == targetHouseholdId) throw StateError('Member is already in this household');

    await _update(tx, 'family_members', memberId, {
      'household_id': targetHouseholdId,
      'is_household_leader': asLeader,
      'lgu': target['lgu'],
      'barangay': target['barangay'],
      'purok': target['purok'],
      'purok_id': target['purok_id'],
      'updated_date': _now(),
    });
    await tx.execute('UPDATE dues_payments SET household_id = ? WHERE member_id = ?', [targetHouseholdId, memberId]);

    // Member counts on a household are encoded by hand, so only raise them when the roster outgrows them.
    final targetCount = (await tx
        .get('SELECT COUNT(*) AS n FROM family_members WHERE household_id = ?', [targetHouseholdId]))['n'] as int;
    await tx.execute(
      'UPDATE households SET total_members = MAX(COALESCE(total_members, 0), ?), '
      'active_members = MAX(COALESCE(active_members, 0), ?), updated_date = ? WHERE id = ?',
      [targetCount, targetCount, _now(), targetHouseholdId],
    );

    var deletedOld = false;
    if (oldId != null && oldId.isNotEmpty) {
      final left =
          (await tx.get('SELECT COUNT(*) AS n FROM family_members WHERE household_id = ?', [oldId]))['n'] as int;
      final dues =
          (await tx.get('SELECT COUNT(*) AS n FROM dues_payments WHERE household_id = ?', [oldId]))['n'] as int;
      if (left == 0 && dues == 0) {
        await tx.execute('DELETE FROM households WHERE id = ?', [oldId]);
        await _log(tx,
            action: 'DELETE',
            entityType: 'Household',
            entityId: oldId,
            details: {'reason': 'emptied by member transfer'});
        deletedOld = true;
      } else {
        await tx.execute(
          'UPDATE households SET household_leader_id = NULL, updated_date = ? WHERE id = ? AND household_leader_id = ?',
          [_now(), oldId, memberId],
        );
      }
    }

    await _log(
      tx,
      action: 'TRANSFER',
      entityType: 'FamilyMember',
      entityId: memberId,
      details: {
        'name': '${member['lastname']}, ${member['firstname']}',
        'from_household_id': oldId,
        'to_household_id': targetHouseholdId,
        'to_household_name': target['household_name'],
        if (asLeader) 'as_leader': true,
      },
    );
    return deletedOld;
  }

  /// Archived members drop off the Members page but keep their household, dues and history.
  Future<void> setMemberArchived(FamilyMember member, bool archived) async {
    await db.writeTransaction((tx) async {
      await _update(tx, 'family_members', member.id, {'is_archived': archived, 'updated_date': _now()});
      await _log(
        tx,
        action: archived ? 'ARCHIVE' : 'UNARCHIVE',
        entityType: 'FamilyMember',
        entityId: member.id,
        details: {'name': member.fullName},
      );
    });
  }

  Future<void> deleteMember(String id) async {
    await db.writeTransaction((tx) async {
      // Keep who was deleted in the log, so Audit Logs can find them by name afterwards.
      final m = await tx.getOptional(
        'SELECT m.lastname, m.firstname, m.middlename, m.extension, m.birth_date, m.lgu, m.barangay, m.purok, '
        'm.household_id, h.household_name FROM family_members m '
        'LEFT JOIN households h ON h.id = m.household_id WHERE m.id = ?',
        [id],
      );
      await tx.execute('DELETE FROM family_members WHERE id = ?', [id]);
      await _log(
        tx,
        action: 'DELETE',
        entityType: 'FamilyMember',
        entityId: id,
        details: m == null
            ? null
            : {
                'name': [
                  '${m['lastname'] ?? ''}, ${m['firstname'] ?? ''}',
                  m['middlename'],
                  m['extension'],
                ].whereType<String>().where((s) => s.trim().isNotEmpty).join(' ').trim(),
                'birth_date': m['birth_date'],
                'lgu': m['lgu'],
                'barangay': m['barangay'],
                'purok': m['purok'],
                'household_id': m['household_id'],
                'household_name': m['household_name'],
              },
      );
    });
  }

  // ==========================================
  // Dues & Ledger
  // ==========================================
  /// [user]'s dues barangays, resolved against `locations`.
  Future<DuesScope> getDuesScope(AppUser user) async {
    if (user.duesCollectsEverywhere) return const DuesScope(everywhere: true);
    final ids = user.duesBarangays.toSet();
    final all = await getLocations();
    return DuesScope(barangays: [
      for (final l in all)
        if (ids.contains(l.id)) l
    ]);
  }

  /// SQL condition limiting rows of [alias] (which has lgu and barangay columns) to [scope].
  static String _duesScopeSql(DuesScope scope, String alias, List<Object?> params) {
    if (scope.everywhere) return '1';
    final keys = scope.keys;
    if (keys.isEmpty) return '0';
    params.addAll(keys);
    return "(${_n('$alias.lgu')} || '|' || ${_n('$alias.barangay')}) IN (${List.filled(keys.length, '?').join(', ')})";
  }

  /// Months covered by a member's non-void payments, as `months_paid`.
  static const _monthsPaidSql = "(SELECT COALESCE(SUM(COALESCE(d.months_covered, 1)), 0) FROM dues_payments d "
      "WHERE d.member_id = m.id AND COALESCE(d.status, 'completed') != 'void') AS months_paid";

  static const _duesMemberSelect = 'SELECT m.id, m.firstname, m.lastname, m.middlename, m.extension, '
      'm.household_id, h.household_name, m.lgu, m.barangay, m.purok, m.membership_date, '
      'm.is_cooperative_member, $_monthsPaidSql '
      'FROM family_members m LEFT JOIN households h ON h.id = m.household_id';

  /// Every word of [query] must match the first, middle or last name of [alias].
  static void _nameWords(String alias, String? query, List<String> where, List<Object?> params) {
    for (final w in (query ?? '').trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty)) {
      final q = '%${_escapeLike(w)}%';
      where.add(
          "($alias.firstname LIKE ? ESCAPE '\\' OR $alias.lastname LIKE ? ESCAPE '\\' OR $alias.middlename LIKE ? ESCAPE '\\')");
      params.addAll([q, q, q]);
    }
  }

  /// Members in [scope] whose name matches [query], by name.
  Future<List<DuesMember>> searchDuesMembers({required DuesScope scope, String? query, int limit = 50}) async {
    final params = <Object?>[];
    final where = [_duesScopeSql(scope, 'm', params)];
    _nameWords('m', query, where, params);
    final rows = await _rows(
      '$_duesMemberSelect ${_whereSql(where)} ORDER BY m.lastname, m.firstname LIMIT ?',
      [...params, limit],
    );
    return rows.map(DuesMember.fromRow).toList();
  }

  /// Households with at least one member in [scope] whose household name, or one of whose
  /// members' names, matches [query]. Members are matched by their own barangay, like the server's
  /// `can_collect_dues_for`, so only in-scope members are listed.
  Future<List<DuesHousehold>> searchDuesHouseholds({required DuesScope scope, String? query, int limit = 30}) async {
    final params = <Object?>[];
    final where = [
      'EXISTS (SELECT 1 FROM family_members s WHERE s.household_id = hh.id AND ${_duesScopeSql(scope, 's', params)})'
    ];
    final words = (query ?? '').trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    if (words.isNotEmpty) {
      final memberWhere = <String>[];
      final memberParams = <Object?>[];
      _nameWords('x', query, memberWhere, memberParams);
      final q = '%${_escapeLike(query!)}%';
      where.add("(hh.household_name LIKE ? ESCAPE '\\' OR EXISTS (SELECT 1 FROM family_members x "
          "WHERE x.household_id = hh.id AND ${memberWhere.join(' AND ')}))");
      params
        ..add(q)
        ..addAll(memberParams);
    }
    final households = await _rows(
      'SELECT hh.id, hh.household_name, hh.lgu, hh.barangay, hh.purok FROM households hh '
      '${_whereSql(where)} ORDER BY hh.household_name LIMIT ?',
      [...params, limit],
    );
    return _withDuesMembers(households, scope);
  }

  /// Unarchived households of [lgu] / [barangay] (and [purok], when given) with their members in
  /// [scope], by purok then name. For the printed collection sheet.
  Future<List<DuesHousehold>> getDuesHouseholdsByPurok({
    required DuesScope scope,
    required String lgu,
    required String barangay,
    String? purok,
  }) async {
    final params = <Object?>[lgu.trim().toUpperCase(), barangay.trim().toUpperCase()];
    final where = [
      'COALESCE(hh.is_archived, 0) = 0',
      "${_n('hh.lgu')} = ?",
      "${_n('hh.barangay')} = ?",
    ];
    if (purok != null) {
      where.add("${_n('hh.purok')} = ?");
      params.add(purok.trim().toUpperCase());
    }
    where.add('EXISTS (SELECT 1 FROM family_members s WHERE s.household_id = hh.id AND ${_duesScopeSql(scope, 's', params)})');
    final households = await _rows(
      'SELECT hh.id, hh.household_name, hh.lgu, hh.barangay, hh.purok FROM households hh '
      "${_whereSql(where)} ORDER BY ${_n('hh.purok')}, hh.household_name",
      params,
    );
    final list = await _withDuesMembers(households, scope);
    return list.where((h) => h.members.isNotEmpty).toList();
  }

  /// A household with its members in [scope], or null when none of its members are.
  Future<DuesHousehold?> getDuesHousehold(String id, DuesScope scope) async {
    final rows = await _rows('SELECT id, household_name, lgu, barangay, purok FROM households WHERE id = ?', [id]);
    final list = await _withDuesMembers(rows, scope);
    return list.isEmpty || list.first.members.isEmpty ? null : list.first;
  }

  /// A member, or null when they are not in [scope].
  Future<DuesMember?> getDuesMember(String id, DuesScope scope) async {
    final params = <Object?>[id];
    final rows = await _rows('$_duesMemberSelect WHERE m.id = ? AND ${_duesScopeSql(scope, 'm', params)}', params);
    return rows.isEmpty ? null : DuesMember.fromRow(rows.first);
  }

  Future<List<DuesHousehold>> _withDuesMembers(List<Map<String, dynamic>> households, DuesScope scope) async {
    if (households.isEmpty) return [];
    final ids = [for (final h in households) h['id']];
    final members = await _rows(
      '$_duesMemberSelect WHERE m.household_id IN (${List.filled(ids.length, '?').join(', ')}) '
      'ORDER BY m.is_household_leader DESC, m.lastname, m.firstname',
      ids,
    );
    final byHousehold = <String, List<DuesMember>>{};
    final elsewhere = <String, int>{};
    for (final r in members) {
      final m = DuesMember.fromRow(r);
      if (scope.covers(m.lgu, m.barangay)) {
        byHousehold.putIfAbsent(m.householdId, () => []).add(m);
      } else {
        elsewhere[m.householdId] = (elsewhere[m.householdId] ?? 0) + 1;
      }
    }
    return [
      for (final h in households)
        DuesHousehold(
          id: h['id'].toString(),
          householdName: h['household_name']?.toString() ?? 'Unnamed Household',
          lgu: h['lgu']?.toString() ?? '',
          barangay: h['barangay']?.toString() ?? '',
          purok: h['purok']?.toString() ?? '',
          members: byHousehold[h['id'].toString()] ?? const [],
          membersElsewhere: elsewhere[h['id'].toString()] ?? 0,
        ),
    ];
  }

  /// Records one receipt: a row per member in [months] (member id → months to pay), each covering
  /// that member's oldest unpaid months. Balances are re-read inside the transaction.
  Future<DuesReceipt> recordDuesPayment({
    required DuesScope scope,
    required Map<String, int> months,
    required List<DuesRate> rates,
    required String paymentMethod,
    required String collectedBy,
    String? referenceNumber,
    String? notes,
  }) async {
    final receiptId = uuid.v4();
    final now = phNow();
    final createdBy = currentAuthUser?.email ?? collectedBy;
    final currentMonth = currentMonthIndex();
    await db.writeTransaction((tx) async {
      var total = 0.0;
      final names = <String>[];
      for (final e in months.entries.where((e) => e.value > 0)) {
        final row = await tx.getOptional('$_duesMemberSelect WHERE m.id = ?', [e.key]);
        if (row == null) throw Exception('Member not found.');
        final member = DuesMember.fromRow(Map<String, dynamic>.from(row));
        // Supabase refuses these (can_collect_dues_for) and the device would drop them on sync.
        if (!scope.covers(member.lgu, member.barangay)) {
          throw Exception('${member.fullName} is in ${member.barangay}, which is not one of your dues barangays.');
        }
        final balance = balanceFor(member, rates, currentMonth: currentMonth);
        if (balance == null) throw Exception('${member.fullName}: ${unbilledReason(member).toLowerCase()}.');
        if (e.value > balance.maxPayableMonths) {
          throw Exception('${member.fullName}: dues can be paid at most $maxMonthsAhead months ahead.');
        }
        final amount = balance.amountFor(e.value);
        total += amount;
        names.add(member.fullName);
        await _insert(
            tx,
            'dues_payments',
            DuesPayment(
              id: uuid.v4(),
              memberId: member.id,
              householdId: member.householdId,
              amount: amount,
              paymentMonth: monthKey(balance.nextUnpaidMonth),
              monthsCovered: e.value,
              paymentDate: now,
              paymentMethod: paymentMethod,
              referenceNumber: referenceNumber,
              notes: notes,
              status: DuesPayment.statusCompleted,
              collectedBy: collectedBy,
              createdBy: createdBy,
              createdDate: now,
              updatedDate: now,
              receiptId: receiptId,
            ).toJson());
      }
      if (names.isEmpty) throw Exception('Choose at least one member and month to pay.');
      await _log(
        tx,
        action: 'CREATE',
        entityType: 'DuesPayment',
        entityId: receiptId,
        details: {'total': total, 'members': names, 'reference': referenceNumber},
      );
    });
    final receipts = await getDuesReceipts(scope: const DuesScope(everywhere: true), receiptId: receiptId);
    return receipts.first;
  }

  /// Ledger filter on `dues_payments d` joined to `family_members m`: rows in [scope] that pass
  /// [filter]. The text query matches whole receipts (reference number, member or household name,
  /// payment month); the period matches payment dates in GMT+8; the location matches the member.
  static List<String> _duesLedgerWhere(DuesScope scope, DuesLedgerFilter filter, List<Object?> params) {
    final where = [_duesScopeSql(scope, 'm', params)];
    final query = filter.query.trim();
    if (query.isNotEmpty) {
      final q = '%${_escapeLike(query)}%';
      where.add('COALESCE(d.receipt_id, d.id) IN (SELECT COALESCE(d2.receipt_id, d2.id) FROM dues_payments d2 '
          'LEFT JOIN family_members m2 ON m2.id = d2.member_id LEFT JOIN households h2 ON h2.id = d2.household_id '
          r"WHERE d2.reference_number LIKE ? ESCAPE '\' OR d2.payment_month LIKE ? ESCAPE '\' "
          r"OR m2.lastname LIKE ? ESCAPE '\' OR m2.firstname LIKE ? ESCAPE '\' OR h2.household_name LIKE ? ESCAPE '\')");
      params.addAll([q, q, q, q, q]);
    }
    final days = filter.days(phToday());
    if (days != null) {
      // payment_date may carry +08:00 (written here) or +00:00 (synced); compare GMT+8 dates.
      where.add("date(d.payment_date, '+8 hours') BETWEEN ? AND ?");
      params.addAll([_isoDay(days.from), _isoDay(days.to)]);
    }
    for (final (col, value) in [('m.lgu', filter.lgu), ('m.barangay', filter.barangay), ('m.purok', filter.purok)]) {
      if (value == null) continue;
      where.add('${_n(col)} = ?');
      params.add(value.trim().toUpperCase());
    }
    return where;
  }

  static String _isoDay(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// Totals for the ledger filter: collected and receipts (void excluded), households that paid,
  /// and the voided receipts and amount.
  Future<({double total, int receipts, int households, int voided, double voidedAmount})> getDuesLedgerTotals({
    required DuesScope scope,
    DuesLedgerFilter filter = const DuesLedgerFilter(),
  }) async {
    final params = <Object?>[];
    final where = _duesLedgerWhere(scope, filter, params);
    const live = "COALESCE(d.status, 'completed') != 'void'";
    final row = await db.get('''
      SELECT COALESCE(SUM(CASE WHEN $live THEN d.amount END), 0) AS total,
        COUNT(DISTINCT CASE WHEN $live THEN COALESCE(d.receipt_id, d.id) END) AS receipts,
        COUNT(DISTINCT CASE WHEN $live THEN d.household_id END) AS households,
        COUNT(DISTINCT CASE WHEN NOT $live THEN COALESCE(d.receipt_id, d.id) END) AS voided,
        COALESCE(SUM(CASE WHEN NOT $live THEN d.amount END), 0) AS voided_amount
      FROM dues_payments d
      LEFT JOIN family_members m ON m.id = d.member_id
      ${_whereSql(where)}
    ''', params);
    return (
      total: (row['total'] as num).toDouble(),
      receipts: row['receipts'] as int,
      households: row['households'] as int,
      voided: row['voided'] as int,
      voidedAmount: (row['voided_amount'] as num).toDouble(),
    );
  }

  /// Non-void amounts the ledger filter matches, per place (the member's LGU, barangay and purok,
  /// upper-cased and trimmed) and payment month (GMT+8), for the fund split. Sorted by place.
  Future<List<({String lgu, String barangay, String purok, Map<int, double> byMonth})>> getDuesCollectedByPurok({
    required DuesScope scope,
    DuesLedgerFilter filter = const DuesLedgerFilter(),
  }) async {
    final params = <Object?>[];
    final where = [..._duesLedgerWhere(scope, filter, params), "COALESCE(d.status, 'completed') != 'void'"];
    final rows = await _rows('''
      SELECT ${_n('m.lgu')} AS lgu, ${_n('m.barangay')} AS barangay, UPPER(TRIM(COALESCE(m.purok, ''))) AS purok,
        strftime('%Y-%m', d.payment_date, '+8 hours') AS month, COALESCE(SUM(d.amount), 0) AS total
      FROM dues_payments d
      LEFT JOIN family_members m ON m.id = d.member_id
      ${_whereSql(where)}
      GROUP BY 1, 2, 3, 4
    ''', params);
    final places = <String, ({String lgu, String barangay, String purok, Map<int, double> byMonth})>{};
    for (final r in rows) {
      final month = parseMonthKey(r['month'] as String?);
      if (month == null) continue;
      final lgu = r['lgu'] as String? ?? '';
      final barangay = r['barangay'] as String? ?? '';
      final purok = r['purok'] as String? ?? '';
      final place = places.putIfAbsent(
          '$lgu|$barangay|$purok', () => (lgu: lgu, barangay: barangay, purok: purok, byMonth: <int, double>{}));
      place.byMonth[month] = (place.byMonth[month] ?? 0) + (r['total'] as num).toDouble();
    }
    // By LGU and barangay, then purok in natural order (P-2 before P-10).
    return places.values.toList()
      ..sort((a, b) {
        final byPlace = '${a.lgu}|${a.barangay}'.compareTo('${b.lgu}|${b.barangay}');
        return byPlace != 0 ? byPlace : _naturalCompare(a.purok, b.purok);
      });
  }

  /// Number of receipts (void included) the ledger filter matches, for the pager.
  Future<int> countDuesReceipts({required DuesScope scope, DuesLedgerFilter filter = const DuesLedgerFilter()}) async {
    final params = <Object?>[];
    final where = _duesLedgerWhere(scope, filter, params);
    final row = await db.get(
      'SELECT COUNT(DISTINCT COALESCE(d.receipt_id, d.id)) AS n FROM dues_payments d '
      'LEFT JOIN family_members m ON m.id = d.member_id ${_whereSql(where)}',
      params,
    );
    return row['n'] as int;
  }

  /// Ledger receipts in [scope] that pass [filter], newest first; [householdId] keeps one
  /// household's payments.
  Future<List<DuesReceipt>> getDuesReceipts({
    required DuesScope scope,
    DuesLedgerFilter filter = const DuesLedgerFilter(),
    String? receiptId,
    String? householdId,
    int page = 0,
    int pageSize = 50,
  }) async {
    final params = <Object?>[];
    final where = _duesLedgerWhere(scope, filter, params);
    if (receiptId != null) {
      where.add('COALESCE(d.receipt_id, d.id) = ?');
      params.add(receiptId);
    }
    if (householdId != null) {
      where.add('d.household_id = ?');
      params.add(householdId);
    }
    final rows = await _rows('''
      SELECT COALESCE(d.receipt_id, d.id) AS rid,
        MIN(d.payment_date) AS payment_date,
        SUM(d.amount) AS total,
        COUNT(*) AS member_count,
        SUM(COALESCE(d.months_covered, 1)) AS months,
        MIN(d.payment_month) AS first_month,
        MAX(substr(date(d.payment_month || '-01', '+' || (COALESCE(d.months_covered, 1) - 1) || ' months'), 1, 7)) AS last_month,
        MAX(d.payment_method) AS payment_method,
        MAX(d.reference_number) AS reference_number,
        MAX(d.notes) AS notes,
        MAX(d.status) AS status,
        MAX(d.void_reason) AS void_reason,
        MAX(d.collected_by) AS collected_by,
        MAX(h.household_name) AS household_name,
        MAX(m.barangay) AS barangay,
        MAX(m.purok) AS purok,
        GROUP_CONCAT(m.lastname || ', ' || m.firstname, '; ') AS member_names
      FROM dues_payments d
      LEFT JOIN family_members m ON m.id = d.member_id
      LEFT JOIN households h ON h.id = d.household_id
      ${_whereSql(where)}
      GROUP BY rid
      ORDER BY payment_date DESC
      LIMIT ? OFFSET ?
    ''', [...params, pageSize, page * pageSize]);
    return rows.map(DuesReceipt.fromRow).toList();
  }

  /// Marks every row of a receipt void; they stay in the ledger but no longer count as paid.
  Future<void> voidDuesReceipt(String receiptId, String reason) async {
    await db.writeTransaction((tx) async {
      await tx.execute(
        'UPDATE dues_payments SET status = ?, void_reason = ?, updated_date = ? WHERE COALESCE(receipt_id, id) = ?',
        [DuesPayment.statusVoid, reason, _now(), receiptId],
      );
      await _log(tx, action: 'VOID', entityType: 'DuesPayment', entityId: receiptId, details: {'reason': reason});
    });
  }

  Future<void> deleteDuesReceipt(String receiptId) async {
    await db.writeTransaction((tx) async {
      await tx.execute('DELETE FROM dues_payments WHERE COALESCE(receipt_id, id) = ?', [receiptId]);
      await _log(tx, action: 'DELETE', entityType: 'DuesPayment', entityId: receiptId);
    });
  }

  /// Corrects the membership date of [memberIds]; balances follow because they are derived from it.
  Future<void> setMembershipDate(List<String> memberIds, DateTime date) async {
    final value =
        '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
    await db.writeTransaction((tx) async {
      for (final id in memberIds) {
        final old =
            await tx.getOptional('SELECT lastname, firstname, membership_date FROM family_members WHERE id = ?', [id]);
        if (old == null || old['membership_date'] == value) continue;
        await tx.execute(
            'UPDATE family_members SET membership_date = ?, updated_date = ? WHERE id = ?', [value, _now(), id]);
        await _log(
          tx,
          action: 'UPDATE_MEMBERSHIP_DATE',
          entityType: 'FamilyMember',
          entityId: id,
          details: {'name': '${old['lastname']}, ${old['firstname']}', 'from': old['membership_date'], 'to': value},
        );
      }
    });
  }

  /// Members registered in [lgu] / [barangay] (their own barangay, as for dues), and how many of
  /// them would change if their membership date became the 1st of [monthIndex].
  Future<({int total, int changing})> countBarangayMembers({
    required String lgu,
    required String barangay,
    required int monthIndex,
  }) async {
    final row = await db.get(
      'SELECT COUNT(*) AS total, COALESCE(SUM(CASE WHEN COALESCE(membership_date, \'\') != ? THEN 1 ELSE 0 END), 0) AS changing '
      'FROM family_members WHERE ${_n('lgu')} = ? AND ${_n('barangay')} = ?',
      ['${monthKey(monthIndex)}-01', lgu.trim().toUpperCase(), barangay.trim().toUpperCase()],
    );
    return (total: row['total'] as int, changing: row['changing'] as int);
  }

  /// Sets every member of [lgu] / [barangay] to the 1st of [monthIndex], replacing their current
  /// membership date. Runs on Supabase (`set_barangay_membership_month`) as one request, so
  /// thousands of member edits never sit in this device's upload queue; the changed rows come back
  /// through sync. Online only. Returns how many members changed.
  Future<int> setBarangayMembershipMonth({
    required String lgu,
    required String barangay,
    required int monthIndex,
  }) async {
    try {
      final changed = await client.rpc('set_barangay_membership_month', params: {
        'p_lgu': lgu,
        'p_barangay': barangay,
        'p_month': monthKey(monthIndex),
      });
      return (changed as num?)?.toInt() ?? 0;
    } on PostgrestException catch (e) {
      throw Exception(e.code == '42501' ? 'You are not allowed to set membership months in $barangay.' : e.message);
    } catch (e) {
      debugPrint('set_barangay_membership_month failed: $e');
      throw Exception('Setting a barangay\'s month needs an internet connection. Try again when online.');
    }
  }

  Stream<List<DuesRate>> watchDuesRates() => db
      .watch('SELECT * FROM dues_rates ORDER BY effective_month')
      .map((rows) => rows.map((r) => DuesRate.fromJson(Map<String, dynamic>.from(r))).toList());

  /// Sets the rate from [effectiveMonth] onward, replacing a rate already set for that month.
  Future<void> saveDuesRate({required double amount, required String effectiveMonth}) async {
    await db.writeTransaction((tx) async {
      final existing = await tx.getOptional('SELECT id FROM dues_rates WHERE effective_month = ?', [effectiveMonth]);
      final now = _now();
      final String id;
      if (existing != null) {
        id = existing['id'] as String;
        await _update(tx, 'dues_rates', id, {'amount': amount, 'updated_at': now});
      } else {
        id = uuid.v4();
        await _insert(tx, 'dues_rates', {
          'id': id,
          'amount': amount,
          'effective_month': effectiveMonth,
          'created_by': currentAuthUser?.email,
          'created_at': now,
          'updated_at': now,
        });
      }
      await _log(tx,
          action: 'SET_DUES_RATE',
          entityType: 'DuesRate',
          entityId: id,
          details: {'amount': amount, 'effective_month': effectiveMonth});
    });
  }

  Future<void> deleteDuesRate(DuesRate rate) async {
    await db.writeTransaction((tx) async {
      await tx.execute('DELETE FROM dues_rates WHERE id = ?', [rate.id]);
      await _log(tx,
          action: 'DELETE',
          entityType: 'DuesRate',
          entityId: rate.id,
          details: {'amount': rate.amount, 'effective_month': rate.effectiveMonth});
    });
  }

  Stream<List<DuesAllocation>> watchDuesAllocations() => db
      .watch('SELECT * FROM dues_allocations ORDER BY effective_month')
      .map((rows) => rows.map((r) => DuesAllocation.fromJson(Map<String, dynamic>.from(r))).toList());

  /// Sets the fund split (percentages summing to 100) from [effectiveMonth] onward, replacing a
  /// split already set for that month.
  Future<void> saveDuesAllocation({required Map<DuesFund, double> percents, required String effectiveMonth}) async {
    final total = DuesFund.values.fold<double>(0, (sum, f) => sum + (percents[f] ?? 0));
    if ((total - 100).abs() > 0.001) throw Exception('The percentages must add up to 100%.');
    final values = {for (final f in DuesFund.values) f.column: percents[f] ?? 0};
    await db.writeTransaction((tx) async {
      final existing =
          await tx.getOptional('SELECT id FROM dues_allocations WHERE effective_month = ?', [effectiveMonth]);
      final now = _now();
      final String id;
      if (existing != null) {
        id = existing['id'] as String;
        await _update(tx, 'dues_allocations', id, {...values, 'updated_at': now});
      } else {
        id = uuid.v4();
        await _insert(tx, 'dues_allocations', {
          'id': id,
          'effective_month': effectiveMonth,
          ...values,
          'created_by': currentAuthUser?.email,
          'created_at': now,
          'updated_at': now,
        });
      }
      await _log(tx,
          action: 'SET_DUES_ALLOCATION',
          entityType: 'DuesAllocation',
          entityId: id,
          details: {'effective_month': effectiveMonth, ...values});
    });
  }

  Future<void> deleteDuesAllocation(DuesAllocation allocation) async {
    await db.writeTransaction((tx) async {
      await tx.execute('DELETE FROM dues_allocations WHERE id = ?', [allocation.id]);
      await _log(tx,
          action: 'DELETE',
          entityType: 'DuesAllocation',
          entityId: allocation.id,
          details: {'effective_month': allocation.effectiveMonth});
    });
  }

  // ==========================================
  // Form Tracking Batches CRUD
  // ==========================================
  /// [lgu] matches through `locations`, since `form_tracking` only stores the barangay name.
  /// Rows come in order of when they entered their current status (submission date for rows from
  /// before that was tracked), newest first unless [oldestFirst].
  Future<List<FormTracking>> getFormBatches({
    String? query,
    String? status,
    String? lgu,
    String? barangay,
    bool oldestFirst = false,
  }) async {
    try {
      final where = <String>[];
      final params = <Object?>[];
      if (status != null && status.isNotEmpty && status != 'All') {
        where.add('status = ?');
        params.add(status);
      }
      if (query != null && query.trim().isNotEmpty) {
        final q = '%${_escapeLike(query)}%';
        where.add(
            r"(barangay LIKE ? ESCAPE '\' OR purok LIKE ? ESCAPE '\' OR submitted_by LIKE ? ESCAPE '\' OR received_by LIKE ? ESCAPE '\')");
        params.addAll([q, q, q, q]);
      }
      if (lgu != null && lgu.isNotEmpty) {
        where.add("UPPER(TRIM(barangay)) IN (SELECT UPPER(TRIM(barangay)) FROM locations WHERE UPPER(TRIM(lgu)) = ?)");
        params.add(lgu.trim().toUpperCase());
      }
      if (barangay != null && barangay.isNotEmpty) {
        where.add('UPPER(TRIM(barangay)) = ?');
        params.add(barangay.trim().toUpperCase());
      }
      final rows = await _rows(
        'SELECT * FROM form_tracking ${_whereSql(where)} '
        // julianday: the server sends UTC times and the device writes PH times, so compare instants, not text.
        'ORDER BY julianday(COALESCE(status_changed_at, created_at)) ${oldestFirst ? 'ASC' : 'DESC'}, '
        'julianday(created_at) ${oldestFirst ? 'ASC' : 'DESC'}',
        params,
      );
      return rows.map(FormTracking.fromJson).toList();
    } catch (e) {
      return [];
    }
  }

  Future<void> createFormBatches(List<FormTracking> batches) async {
    await db.writeTransaction((tx) async {
      for (final batch in batches) {
        final payload = batch.toJson();
        payload['status_changed_at'] = payload['created_at'];
        await _insert(tx, 'form_tracking', payload);
        await _log(
          tx,
          action: 'CREATE',
          entityType: 'FormTracking',
          entityId: batch.id,
          details: {'barangay': batch.barangay, 'purok': batch.purok, 'number_of_forms': batch.numberOfForms},
        );
      }
    });
  }

  Future<FormTracking> updateFormBatch(FormTracking batch) async {
    final payload = batch.toJson();
    payload['updated_at'] = _now();
    await db.writeTransaction((tx) async {
      // Restart the day count only when the row moves to another column, not on other edits.
      final current = await tx.getOptional('SELECT status FROM form_tracking WHERE id = ?', [batch.id]);
      if (current?['status'] != batch.status) payload['status_changed_at'] = payload['updated_at'];
      await _update(tx, 'form_tracking', batch.id, payload);
      await _log(
        tx,
        action: 'UPDATE',
        entityType: 'FormTracking',
        entityId: batch.id,
        details: {'status': batch.status, 'number_of_forms': batch.numberOfForms},
      );
    });
    return FormTracking.fromJson((await _getRow('form_tracking', batch.id))!);
  }

  Future<void> deleteFormBatch(String id) async {
    await db.writeTransaction((tx) async {
      await tx.execute('DELETE FROM form_tracking WHERE id = ?', [id]);
      await _log(tx, action: 'DELETE', entityType: 'FormTracking', entityId: id);
    });
  }

  // ==========================================
  // Voters & Verification (Tropa Finder / Registration)
  // ==========================================
  /// WHERE clause shared by the local voter searches: name contains-matches, exact (case-insensitive)
  /// barangay, and LGU.
  ({List<String> where, List<Object?> params}) _voterWhere({
    String? lastName,
    String? firstName,
    String? middleName,
    String? lgu,
    String? barangay,
  }) {
    bool has(String? v) => v != null && v.trim().isNotEmpty;
    final where = <String>[];
    final params = <Object?>[];
    void contains(String col, String v) {
      where.add("v.$col LIKE ? ESCAPE '\\'");
      params.add('%${_escapeLike(v)}%');
    }

    if (has(lastName)) contains('lastname', lastName!);
    if (has(firstName)) contains('firstname', firstName!);
    if (has(middleName)) contains('middlename', middleName!);
    if (has(barangay) && !_isAllFilter(barangay!)) {
      where.add(r"v.brgy LIKE ? ESCAPE '\'");
      params.add(_escapeLike(barangay));
    }
    if (has(lgu) && !_isAllFilter(lgu!)) {
      where.add('UPPER(v.lgu) = UPPER(?)');
      params.add(lgu.trim());
    }
    return (where: where, params: params);
  }

  static bool _isAllFilter(String v) => v == 'All' || v == 'All Barangays' || v == 'All LGUs';

  /// Local voters joined with their flags; flags are synced separately in `voter_flags`.
  static const _localVoterSelect = 'SELECT v.*, f.voter_id IS NOT NULL AS is_flagged, f.reason AS flag_reason '
      'FROM voters v '
      'LEFT JOIN (SELECT voter_id, MAX(reason) AS reason FROM voter_flags GROUP BY voter_id) f ON f.voter_id = v.id';

  /// Whether to search the installed voter snapshot: it must be installed and cover the requested
  /// LGU (or all LGUs). Otherwise the caller queries Supabase.
  Future<bool> _useLocalVoters(String? lgu) async {
    if (lgu != null &&
        lgu.trim().isNotEmpty &&
        !_isAllFilter(lgu) &&
        !snapshotVoterLgus.contains(lgu.trim().toUpperCase())) {
      return false;
    }
    try {
      return await db.getOptional("SELECT 1 FROM voter_snapshot_info WHERE id = 'current'") != null;
    } catch (_) {
      return false;
    }
  }

  /// Searches the COMELEC voters registry by name (contains match), optionally narrowed by barangay/LGU.
  /// Uses the offline snapshot for its LGUs and Supabase for the rest.
  Future<List<VoterSearchResult>> searchVoterRegistry({
    String? lastName,
    String? firstName,
    String? middleName,
    String? lgu,
    String? barangay,
    int limit = 50,
  }) async {
    bool has(String? v) => v != null && v.trim().isNotEmpty;
    if (!has(lastName) && !has(firstName) && !has(middleName)) {
      return [];
    }
    if (!await _useLocalVoters(lgu)) {
      return _searchVoterRegistryOnline(
          lastName: lastName, firstName: firstName, middleName: middleName, lgu: lgu, barangay: barangay, limit: limit);
    }
    try {
      final w =
          _voterWhere(lastName: lastName, firstName: firstName, middleName: middleName, lgu: lgu, barangay: barangay);
      final rows = await _rows(
        '$_localVoterSelect ${_whereSql(w.where)} ORDER BY v.lastname, v.firstname LIMIT ?',
        [...w.params, limit],
      );
      return rows.map(VoterSearchResult.fromVoterRow).toList();
    } catch (_) {
      return [];
    }
  }

  Future<List<VoterSearchResult>> _searchVoterRegistryOnline({
    String? lastName,
    String? firstName,
    String? middleName,
    String? lgu,
    String? barangay,
    int limit = 50,
  }) async {
    bool has(String? v) => v != null && v.trim().isNotEmpty;
    bool isAll(String v) => v == 'All' || v == 'All Barangays' || v == 'All LGUs';

    try {
      var req = client.from('voters').select();
      if (has(lastName)) req = req.ilike('lastname', '%${lastName!.trim()}%');
      if (has(firstName)) req = req.ilike('firstname', '%${firstName!.trim()}%');
      if (has(middleName)) req = req.ilike('middlename', '%${middleName!.trim()}%');
      if (has(barangay) && !isAll(barangay!)) req = req.ilike('brgy', barangay.trim());

      final response = await req.order('lastname', ascending: true).order('firstname', ascending: true).limit(limit);
      var results =
          (response as List).map((row) => VoterSearchResult.fromVoterRow(row as Map<String, dynamic>)).toList();

      // LGU is filtered locally because not every voters import carries an `lgu` column
      if (has(lgu) && !isAll(lgu!)) {
        results = results.where((r) => r.lgu.isEmpty || r.lgu.toUpperCase() == lgu.toUpperCase()).toList();
      }
      return results;
    } catch (_) {
      return [];
    }
  }

  /// Distinct (lgu, barangay) pairs from the `locations` table, used to populate LGU/Barangay filters.
  Future<List<LocationOption>> getLocations() async {
    try {
      final rows = await _rows(
        "SELECT id, UPPER(TRIM(COALESCE(lgu, ''))) AS lgu, UPPER(TRIM(COALESCE(barangay, ''))) AS barangay, latitude, longitude "
        "FROM locations WHERE TRIM(COALESCE(lgu, '')) != '' OR TRIM(COALESCE(barangay, '')) != ''",
      );
      return rows
          .map((r) => (
                id: r['id']?.toString() ?? '',
                lgu: r['lgu'] as String,
                barangay: r['barangay'] as String,
                latitude: (r['latitude'] as num?)?.toDouble(),
                longitude: (r['longitude'] as num?)?.toDouble(),
              ))
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// Puroks of one `locations` row (linked by `puroks.location_id`), in natural order (P-2 before P-10).
  /// Reads the local PowerSync copy first and falls back to Supabase when `puroks` isn't synced.
  Future<List<({String id, String name})>> getPuroks(String locationId) async {
    var rows = <Map<String, dynamic>>[];
    try {
      rows = await _rows('SELECT id, name FROM puroks WHERE location_id = ?', [locationId]);
    } catch (_) {}
    if (rows.isEmpty) {
      try {
        final res = await client.from('puroks').select('id, name').eq('location_id', locationId);
        rows = List<Map<String, dynamic>>.from(res);
      } catch (_) {
        return [];
      }
    }
    final puroks = rows
        .map((r) => (id: r['id']?.toString() ?? '', name: r['name']?.toString().trim() ?? ''))
        .where((p) => p.name.isNotEmpty)
        .toList()
      ..sort((a, b) => _naturalCompare(a.name, b.name));
    return puroks;
  }

  /// Compares strings treating digit runs as numbers, so "P-2" < "P-10".
  static int _naturalCompare(String a, String b) {
    final re = RegExp(r'(\d+)|(\D+)');
    final pa = re.allMatches(a.toUpperCase()).map((m) => m.group(0)!).toList();
    final pb = re.allMatches(b.toUpperCase()).map((m) => m.group(0)!).toList();
    for (var i = 0; i < pa.length && i < pb.length; i++) {
      final na = int.tryParse(pa[i]);
      final nb = int.tryParse(pb[i]);
      final c = (na != null && nb != null) ? na.compareTo(nb) : pa[i].compareTo(pb[i]);
      if (c != 0) return c;
    }
    return pa.length.compareTo(pb.length);
  }

  /// `voters.status` spellings for a Tropa Finder status filter. Tropa Finder only lists MEMBERS, HHL
  /// and PC voters, so no status (or 'All') means all three.
  static List<String> _voterStatusValues(String? status) {
    const groups = {
      'MEMBERS': ['MEMBER', 'MEMBERS'],
      'HHL': ['HHL', 'HL'],
      'PC': ['PC'],
    };
    return groups[status?.trim().toUpperCase()] ?? [for (final g in groups.values) ...g];
  }

  /// Name cleanup shared by the member match: upper case, no dots or commas, trimmed.
  static String _normNameSql(String col) => "UPPER(TRIM(REPLACE(REPLACE(COALESCE($col, ''), '.', ''), ',', '')))";

  /// CTE `tm` of cooperative members with their names already cleaned up, keyed by `last|first`.
  /// Materialized once per query so SQLite indexes `k`; cleaning names per voter instead scans every
  /// member for every voter, which takes minutes for a printout.
  static final String _tropaMembersCte = 'WITH tm AS MATERIALIZED (SELECT '
      "${_normNameSql('lastname')} || '|' || ${_normNameSql('firstname')} AS k, "
      '${_normNameSql('middlename')} AS mid, ${_normNameSql('extension')} AS ext, ${_normNameSql('lgu')} AS lgu '
      'FROM family_members WHERE is_cooperative_member = 1) ';

  /// Subquery over [_tropaMembersCte] finding a cooperative member who is voter `v`, matched by name
  /// like scripts/match_family_voters.sql: last and first names equal; middle names equal, one the
  /// other's initial, or either blank; extensions and LGUs equal or either blank.
  static final String _tropaMemberMatchSql = () {
    const n = _normNameSql;
    String blankOrEqual(String a, String b) => "($a = '' OR $b = '' OR $a = $b)";
    final vm = n('v.middlename');
    return "SELECT 1 FROM tm WHERE tm.k = ${n('v.lastname')} || '|' || ${n('v.firstname')} "
        'AND (${blankOrEqual('tm.mid', vm)} '
        'OR (LENGTH(tm.mid) = 1 AND tm.mid = SUBSTR($vm, 1, 1)) OR (LENGTH($vm) = 1 AND $vm = SUBSTR(tm.mid, 1, 1))) '
        "AND ${blankOrEqual('tm.ext', n('v.ext'))} AND ${blankOrEqual('tm.lgu', n('v.lgu'))}";
  }();

  /// Dart version of [_tropaMemberMatchSql] for voters fetched from Supabase, checked against the
  /// cooperative members synced to this device.
  Future<bool Function(Voter)> _tropaMemberMatcher() async {
    String n(String? s) =>
        (s ?? '').toUpperCase().replaceAll(RegExp(r'[.,]'), '').replaceAll(RegExp(r'\s+'), ' ').trim();
    bool blankOrEqual(String a, String b) => a.isEmpty || b.isEmpty || a == b;
    final members = <String, List<Map<String, dynamic>>>{};
    final rows = await _rows('SELECT lastname, firstname, middlename, extension, lgu FROM family_members '
        'WHERE is_cooperative_member = 1');
    for (final r in rows) {
      members.putIfAbsent('${n(r['lastname']?.toString())}|${n(r['firstname']?.toString())}', () => []).add(r);
    }
    return (v) {
      final vm = n(v.middlename);
      return (members['${n(v.lastname)}|${n(v.firstname)}'] ?? const []).any((m) {
        final mm = n(m['middlename']?.toString());
        return (blankOrEqual(mm, vm) ||
                (mm.length == 1 && vm.startsWith(mm)) ||
                (vm.length == 1 && mm.startsWith(vm))) &&
            blankOrEqual(n(m['extension']?.toString()), n(v.ext)) &&
            blankOrEqual(n(m['lgu']?.toString()), n(v.lgu));
      });
    };
  }

  /// Tropa Finder columns voters can be sorted by (local `voters` columns).
  static const voterSortColumns = {
    'lastname', 'firstname', 'middlename', 'ext', 'lgu', 'brgy', 'purok', 'status', 'pc', //
  };

  /// ORDER BY for a local voter search on [sortBy]: blanks (and `-----` placeholders) last, then by
  /// name. Puroks sort naturally, so "P-2" comes before "P-10".
  static String _voterOrderSql(String sortBy, bool ascending) {
    final dir = ascending ? 'ASC' : 'DESC';
    if (sortBy == 'lastname' || !voterSortColumns.contains(sortBy)) {
      return 'ORDER BY v.lastname $dir, v.firstname $dir';
    }
    final blanksLast = "(v.$sortBy IS NULL OR TRIM(v.$sortBy, '- ') = '')";
    if (sortBy == 'purok') {
      // Split "P-4A" into its text before the number ("P-") and the rest ("4A", cast to 4)
      const u = "UPPER(TRIM(COALESCE(v.purok, '')))";
      const rest = "LTRIM($u, 'ABCDEFGHIJKLMNOPQRSTUVWXYZ -.#_/')";
      const prefix = 'SUBSTR($u, 1, LENGTH($u) - LENGTH($rest))';
      return 'ORDER BY $blanksLast, $prefix $dir, CAST($rest AS INTEGER) $dir, $u $dir, v.lastname, v.firstname';
    }
    return 'ORDER BY $blanksLast, v.$sortBy $dir, v.lastname, v.firstname';
  }

  /// Queries the COMELEC voters registry only (never `family_members`, which is only consulted to
  /// leave out Tropa members when [notTropaMember] is set). Uses the offline snapshot for its LGUs
  /// and Supabase for the rest.
  Future<List<Voter>> getVoters({
    String? lastName,
    String? firstName,
    String? middleName,
    String? lgu,
    String? barangay,
    bool? flaggedOnly,
    String? status,
    bool notTropaMember = false,
    int limit = 100,
    int offset = 0,
    String sortBy = 'lastname',
    bool sortAscending = true,
  }) async {
    final statuses = _voterStatusValues(status);
    if (!await _useLocalVoters(lgu)) {
      return _withLocalFlags(await _getVotersOnline(
          lastName: lastName,
          firstName: firstName,
          middleName: middleName,
          lgu: lgu,
          barangay: barangay,
          flaggedOnly: flaggedOnly,
          statuses: statuses,
          notTropaMember: notTropaMember,
          limit: limit,
          offset: offset,
          sortBy: sortBy,
          sortAscending: sortAscending));
    }
    try {
      final w =
          _voterWhere(lastName: lastName, firstName: firstName, middleName: middleName, lgu: lgu, barangay: barangay);
      if (flaggedOnly == true) w.where.add('f.voter_id IS NOT NULL');
      if (statuses.isNotEmpty) {
        w.where.add('UPPER(TRIM(v.status)) IN (${List.filled(statuses.length, '?').join(', ')})');
        w.params.addAll(statuses);
      }
      if (notTropaMember) w.where.add('NOT EXISTS ($_tropaMemberMatchSql)');
      final rows = await _rows(
        '${notTropaMember ? _tropaMembersCte : ''}'
        '$_localVoterSelect ${_whereSql(w.where)} ${_voterOrderSql(sortBy, sortAscending)} LIMIT ? OFFSET ?',
        [...w.params, limit, offset],
      );
      return rows.map(Voter.fromJson).toList();
    } catch (e) {
      return [];
    }
  }

  Future<List<Voter>> _getVotersOnline({
    String? lastName,
    String? firstName,
    String? middleName,
    String? lgu,
    String? barangay,
    bool? flaggedOnly,
    List<String> statuses = const [],
    bool notTropaMember = false,
    int limit = 100,
    int offset = 0,
    String sortBy = 'lastname',
    bool sortAscending = true,
  }) async {
    bool has(String? v) => v != null && v.trim().isNotEmpty && v != 'All';
    // `ext` and `lgu` aren't in every voters import, so those sort by name online
    const onlineSortColumns = {'firstname', 'middlename', 'brgy', 'purok', 'status', 'pc'};

    try {
      PostgrestTransformBuilder<PostgrestList> query(int from, int to) {
        var req = client.from('voters').select();
        if (has(lastName)) req = req.ilike('lastname', '%${lastName!.trim()}%');
        if (has(firstName)) req = req.ilike('firstname', '%${firstName!.trim()}%');
        if (has(middleName)) req = req.ilike('middlename', '%${middleName!.trim()}%');
        if (has(barangay)) req = req.ilike('brgy', barangay!.trim());
        if (flaggedOnly == true) {
          req = req.eq('is_flagged', true);
        }
        if (statuses.isNotEmpty) req = req.inFilter('status', statuses);
        final byName = !onlineSortColumns.contains(sortBy);
        final sorted = byName
            ? req.order('lastname', ascending: sortAscending).order('firstname', ascending: sortAscending)
            : req
                .order(sortBy, ascending: sortAscending, nullsFirst: false)
                .order('lastname', ascending: true)
                .order('firstname', ascending: true);
        return sorted.range(from, to);
      }

      // LGU is filtered locally because not every voters import carries an `lgu` column, and members
      // can't be joined server-side. With either filter, read in chunks and page over what's kept.
      if (!has(lgu) && !notTropaMember) {
        final response = await query(offset, offset + limit - 1);
        return response.map(Voter.fromJson).toList();
      }
      final isMember = notTropaMember ? await _tropaMemberMatcher() : null;
      const chunk = 500, maxChunks = 20;
      final kept = <Voter>[];
      for (var i = 0; i < maxChunks && kept.length < offset + limit; i++) {
        final response = await query(i * chunk, (i + 1) * chunk - 1);
        kept.addAll(response.map(Voter.fromJson).where((v) =>
            (!has(lgu) || v.lgu.isEmpty || v.lgu.toUpperCase() == lgu!.toUpperCase()) &&
            !(isMember?.call(v) ?? false)));
        if (response.length < chunk) break;
      }
      return kept.skip(offset).take(limit).toList();
    } catch (e) {
      return [];
    }
  }

  /// Blocklists (flags) a voter. Stored in `voter_flags`, which syncs to Supabase (a trigger there
  /// also sets `voters.is_flagged`), so this works offline. [photoPath] comes from
  /// [uploadBlocklistPhoto].
  Future<void> flagVoter(String id, String reason, {String? photoPath}) async {
    await db.writeTransaction((tx) async {
      await _insert(tx, 'voter_flags', {
        'id': uuid.v4(),
        'voter_id': id,
        'reason': reason,
        'flagged_by': currentAuthUser?.email,
        'photo_path': photoPath,
        'created_at': _now(),
      });
      await _log(tx, action: 'FLAG_VOTER', entityType: 'Voter', entityId: id, details: {
        'reason': reason,
        if (photoPath != null) 'photo_path': photoPath,
      });
    });
  }

  /// The voter's blocklist entries, newest first.
  Future<List<VoterFlag>> getVoterFlags(String voterId) async {
    final rows = await _rows('SELECT * FROM voter_flags WHERE voter_id = ? ORDER BY created_at DESC', [voterId]);
    return rows.map(VoterFlag.fromJson).toList();
  }

  /// Newest blocklist entry for each of [voterIds] that is blocklisted (this device's synced
  /// `voter_flags`, so it works offline).
  Future<Map<String, VoterFlag>> blocklistEntries(Iterable<String> voterIds) async {
    final ids = voterIds.where((i) => i.isNotEmpty).toSet().toList();
    if (ids.isEmpty) return {};
    final out = <String, VoterFlag>{};
    // Stay well under SQLite's bound-parameter limit
    for (var i = 0; i < ids.length; i += 500) {
      final chunk = ids.sublist(i, i + 500 > ids.length ? ids.length : i + 500);
      final rows = await _rows(
        'SELECT * FROM voter_flags WHERE voter_id IN (${List.filled(chunk.length, '?').join(', ')}) '
        'ORDER BY created_at DESC',
        chunk,
      );
      for (final r in rows) {
        final f = VoterFlag.fromJson(r);
        out.putIfAbsent(f.voterId, () => f);
      }
    }
    return out;
  }

  /// Blocklisted voters in the installed voter list with exactly this last and first name, for
  /// people encoded by hand (not picked from the voter search). Empty without the voter list.
  Future<List<({Voter voter, VoterFlag flag})>> blocklistedVotersNamed(String lastName, String firstName) async {
    final last = lastName.trim().toUpperCase(), first = firstName.trim().toUpperCase();
    if (last.isEmpty || first.isEmpty) return const [];
    try {
      final rows = await _rows(
        '$_localVoterSelect WHERE f.voter_id IS NOT NULL '
        'AND UPPER(TRIM(v.lastname)) = ? AND UPPER(TRIM(v.firstname)) = ? LIMIT 5',
        [last, first],
      );
      final voters = rows.map(Voter.fromJson).toList();
      final flags = await blocklistEntries(voters.map((v) => v.id));
      return [
        for (final v in voters)
          if (flags[v.id] != null) (voter: v, flag: flags[v.id]!),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// Takes a voter off the blocklist by deleting their `voter_flags` rows (admins only; Supabase
  /// refuses the delete for anyone else, and a trigger there clears `voters.is_flagged`).
  Future<void> unflagVoter(String id, {String? note}) async {
    await db.writeTransaction((tx) async {
      await tx.execute('DELETE FROM voter_flags WHERE voter_id = ?', [id]);
      await _log(tx, action: 'UNFLAG_VOTER', entityType: 'Voter', entityId: id, details: {
        if (note != null && note.isNotEmpty) 'note': note,
      });
    });
  }

  /// Applies this device's `voter_flags` to voters read from Supabase, so a new blocklisting shows
  /// at once, before it has uploaded. Flags are only added here, never cleared: a device still
  /// syncing could otherwise hide real ones.
  Future<List<Voter>> _withLocalFlags(List<Voter> voters) async {
    if (voters.isEmpty) return voters;
    try {
      final ids = [for (final v in voters) v.id];
      final rows = await _rows(
        'SELECT voter_id, MAX(reason) AS reason FROM voter_flags '
        'WHERE voter_id IN (${List.filled(ids.length, '?').join(', ')}) GROUP BY voter_id',
        ids,
      );
      final flags = {for (final r in rows) r['voter_id'].toString(): r['reason']?.toString()};
      return [
        for (final v in voters)
          flags.containsKey(v.id) && !v.isFlagged ? v.withFlag(true, flags[v.id]) : v,
      ];
    } catch (_) {
      return voters;
    }
  }

  // ==========================================
  // Activity Logs Query
  // ==========================================
  /// Online only: activity logs are uploaded from every device but never downloaded.
  ///
  /// Newest first, [limit] rows from [offset], with the total number of matches. [query] matches
  /// the user, action, record type or record ID; [actions] / [excludeActions] and [entityTypes]
  /// limit the codes; [fromDay] and [toDay] are inclusive GMT+8 calendar days.
  Future<({List<ActivityLog> logs, int total})> getActivityLogs({
    String query = '',
    List<String>? actions,
    List<String>? excludeActions,
    List<String>? entityTypes,
    DateTime? fromDay,
    DateTime? toDay,
    int offset = 0,
    int limit = 50,
  }) async {
    // Commas, parentheses and quotes would break PostgREST's filter syntax; % and * are wildcards.
    final term = query.trim().replaceAll(RegExp(r'[,()"\\%*]'), ' ').trim();
    try {
      return await _activityLogsPage(term, true, actions, excludeActions, entityTypes, fromDay, toDay, offset, limit);
    } on PostgrestException {
      // search_text comes from the 20261118 migration; before it runs, search without details.
      if (term.isEmpty) return (logs: <ActivityLog>[], total: 0);
      try {
        return await _activityLogsPage(term, false, actions, excludeActions, entityTypes, fromDay, toDay, offset, limit);
      } catch (_) {
        return (logs: <ActivityLog>[], total: 0);
      }
    } catch (e) {
      return (logs: <ActivityLog>[], total: 0);
    }
  }

  /// With [searchText], every word of [term] must appear somewhere in the entry, details
  /// included, so "juan dela cruz" finds "DELA CRUZ, JUAN". Without it, [term] is matched whole
  /// against the user, action, record type and record ID.
  Future<({List<ActivityLog> logs, int total})> _activityLogsPage(
    String term,
    bool searchText,
    List<String>? actions,
    List<String>? excludeActions,
    List<String>? entityTypes,
    DateTime? fromDay,
    DateTime? toDay,
    int offset,
    int limit,
  ) async {
    {
      var q = client.from('activity_logs').select();
      if (term.isNotEmpty) {
        if (searchText) {
          for (final word in term.toLowerCase().split(RegExp(r'\s+'))) {
            q = q.like('search_text', '%$word%');
          }
        } else {
          q = q.or(['user_name', 'action', 'entity_type', 'entity_id'].map((c) => '$c.ilike.%$term%').join(','));
        }
      }
      if (actions != null) q = q.inFilter('action', actions);
      if (excludeActions != null && excludeActions.isNotEmpty) q = q.not('action', 'in', excludeActions);
      if (entityTypes != null) q = q.inFilter('entity_type', entityTypes);
      // A GMT+8 calendar day starts at 16:00 UTC the day before.
      DateTime dayStart(DateTime d) => DateTime.utc(d.year, d.month, d.day).subtract(phOffset);
      if (fromDay != null) q = q.gte('created_at', dayStart(fromDay).toIso8601String());
      if (toDay != null) q = q.lt('created_at', dayStart(toDay).add(const Duration(days: 1)).toIso8601String());

      final response = await q
          .order('created_at', ascending: false)
          .range(offset, offset + limit - 1)
          .count(CountOption.exact);
      final logs = response.data.map((row) => ActivityLog.fromJson(row)).toList();
      return (logs: logs, total: response.count);
    }
  }

  // ==========================================
  // Users & RBAC Permissions
  // ==========================================
  Future<List<AppUser>> getUsers() async {
    try {
      final rows = await _rows('SELECT * FROM users ORDER BY created_date DESC');
      return rows.map(AppUser.fromJson).toList();
    } catch (e) {
      return [];
    }
  }

  Future<AppUser?> getCurrentAppUser() async {
    try {
      final authUser = currentAuthUser;
      if (authUser == null) return null;
      final email = authUser.email;

      // Local first, so an offline cold start still knows the user's permissions.
      // Profile rows created outside Supabase Auth may not share the auth id; match by email instead.
      var row = await _getRow('users', authUser.id);
      if (row == null && email != null && email.isNotEmpty) {
        final rows = await _rows('SELECT * FROM users WHERE email LIKE ? LIMIT 1', [email]);
        if (rows.isNotEmpty) row = rows.first;
      }
      if (row != null) return AppUser.fromJson(row);

      // First login on this device: users hasn't synced yet, so ask Supabase.
      var res = await client.from('users').select().eq('id', authUser.id).maybeSingle();
      if (res == null && email != null && email.isNotEmpty) {
        res = await client.from('users').select().ilike('email', email).limit(1).maybeSingle();
      }

      if (res == null) {
        debugPrint('No users row found for auth user ${authUser.id} ($email)');
        return null;
      }
      return AppUser.fromJson(res);
    } catch (e) {
      debugPrint('Failed to load users row: $e');
      return null;
    }
  }

  Future<AppUser> updateAppUser(AppUser user) async {
    final payload = user.toJson();
    payload['updated_date'] = _now();
    await db.writeTransaction((tx) async {
      await _update(tx, 'users', user.id, payload);
      await _log(
        tx,
        action: 'UPDATE_USER',
        entityType: 'User',
        entityId: user.id,
        details: {
          'permissions': user.permissions,
          'dues_barangays': user.duesBarangays,
          'sync_assigned_only': user.syncAssignedOnly,
        },
      );
    });
    return AppUser.fromJson((await _getRow('users', user.id))!);
  }

  /// Records the sign-in time shown in Settings > Users. Best effort.
  Future<void> touchLastLogin(String userId) async {
    try {
      await db.execute('UPDATE users SET last_login = ? WHERE id = ?', [_now(), userId]);
    } catch (_) {}
  }

  /// Creates a Supabase Auth account plus its `users` profile (same id) through the
  /// `admin-users` Edge Function, which holds the service-role key. Online only.
  Future<AppUser> createUserAccount({
    required String email,
    required String password,
    required String firstname,
    required String lastname,
    required List<String> permissions,
    List<String> duesBarangays = const [],
    bool syncAssignedOnly = false,
  }) async {
    final data = await _adminUsers({
      'action': 'create',
      'email': email,
      'password': password,
      'firstname': firstname,
      'lastname': lastname,
      'permissions': permissions,
      'dues_barangays': duesBarangays,
      'sync_assigned_only': syncAssignedOnly,
    });
    final user = AppUser.fromJson(Map<String, dynamic>.from(data['user'] as Map));
    await logActivity(
      action: 'CREATE_USER',
      entityType: 'User',
      entityId: user.id,
      details: {'email': email, 'permissions': permissions},
    );
    return user;
  }

  /// Sets a new password for another user's Auth account. Online only.
  Future<void> setUserPassword(String userId, String password) async {
    await _adminUsers({'action': 'set_password', 'user_id': userId, 'password': password});
    await logActivity(action: 'RESET_PASSWORD', entityType: 'User', entityId: userId);
  }

  /// Activates or deactivates (bans) a user's Auth account and profile. Online only.
  Future<void> setUserStatus(String userId, String status) async {
    await _adminUsers({'action': 'set_status', 'user_id': userId, 'status': status});
    // Mirror locally so the list updates before the change syncs back down.
    await db.execute('UPDATE users SET status = ?, updated_date = ? WHERE id = ?', [status, _now(), userId]);
    await logActivity(
      action: status == 'active' ? 'ACTIVATE_USER' : 'DEACTIVATE_USER',
      entityType: 'User',
      entityId: userId,
    );
  }

  /// Permanently deletes a user's profile and Auth account. Online only.
  Future<void> deleteUserAccount(AppUser user) async {
    await _adminUsers({'action': 'delete', 'user_id': user.id});
    // Mirror locally so the list updates before the change syncs back down.
    await db.execute('DELETE FROM users WHERE id = ?', [user.id]);
    await logActivity(action: 'DELETE_USER', entityType: 'User', entityId: user.id, details: {'email': user.email});
  }

  Future<Map<String, dynamic>> _adminUsers(Map<String, dynamic> body) async {
    try {
      final res = await client.functions.invoke('admin-users', body: body);
      return Map<String, dynamic>.from(res.data as Map);
    } on FunctionException catch (e) {
      final details = e.details;
      final message = details is Map ? details['error']?.toString() : null;
      throw Exception(message ?? 'User management request failed (${e.status}).');
    } catch (e) {
      debugPrint('admin-users call failed: $e');
      throw Exception('Could not reach the server. Managing user accounts requires an internet connection.');
    }
  }

  // ==========================================
  // Locations (barangays) & Puroks
  // ==========================================
  static const _norm = "UPPER(TRIM(COALESCE(%s, '')))";
  static String _n(String col) => _norm.replaceAll('%s', col);

  /// Every `locations` row with household, member and purok counts. Households and members
  /// reference a barangay by its LGU + barangay text, matched case- and space-insensitively.
  Future<List<Location>> getLocationsAdmin() async {
    final rows = await _rows('''
      SELECT l.id, l.lgu, l.barangay, l.latitude, l.longitude, l.dues_start_month,
        COALESCE(h.n, 0) AS household_count,
        COALESCE(m.n, 0) AS member_count,
        (SELECT COUNT(*) FROM puroks p WHERE p.location_id = l.id) AS purok_count
      FROM locations l
      LEFT JOIN (SELECT ${_n('lgu')} AS lgu, ${_n('barangay')} AS brgy, COUNT(*) AS n FROM households GROUP BY 1, 2) h
        ON h.lgu = ${_n('l.lgu')} AND h.brgy = ${_n('l.barangay')}
      LEFT JOIN (SELECT ${_n('lgu')} AS lgu, ${_n('barangay')} AS brgy, COUNT(*) AS n FROM family_members GROUP BY 1, 2) m
        ON m.lgu = ${_n('l.lgu')} AND m.brgy = ${_n('l.barangay')}
      ORDER BY ${_n('l.lgu')}, ${_n('l.barangay')}
    ''');
    return rows.map(Location.fromJson).toList();
  }

  Future<void> _checkUniqueLocation(String lgu, String barangay, {String? exceptId}) async {
    final dup = await db.getOptional(
      "SELECT id FROM locations WHERE ${_n('lgu')} = ? AND ${_n('barangay')} = ? AND id != ?",
      [lgu.trim().toUpperCase(), barangay.trim().toUpperCase(), exceptId ?? ''],
    );
    if (dup != null) throw Exception('$barangay, $lgu already exists.');
  }

  Future<Location> createLocation({
    required String lgu,
    required String barangay,
    double? latitude,
    double? longitude,
  }) async {
    await _checkUniqueLocation(lgu, barangay);
    final id = uuid.v4();
    await db.writeTransaction((tx) async {
      await _insert(tx, 'locations', {
        'id': id,
        'lgu': lgu.trim().toUpperCase(),
        'barangay': barangay.trim().toUpperCase(),
        'latitude': latitude,
        'longitude': longitude,
      });
      await _log(tx,
          action: 'CREATE', entityType: 'Location', entityId: id, details: {'lgu': lgu, 'barangay': barangay});
    });
    return Location.fromJson((await _getRow('locations', id))!);
  }

  /// Renaming is blocked while households or members use the barangay, since they store its name as text.
  Future<void> updateLocation(
    Location before, {
    required String lgu,
    required String barangay,
    double? latitude,
    double? longitude,
  }) async {
    final newLgu = lgu.trim().toUpperCase();
    final newBrgy = barangay.trim().toUpperCase();
    final renamed = newLgu != before.lgu.trim().toUpperCase() || newBrgy != before.barangay.trim().toUpperCase();
    if (renamed) {
      if (before.inUse) {
        throw Exception('Cannot rename ${before.barangay}: ${before.householdCount} households and '
            '${before.memberCount} members are registered under it.');
      }
      await _checkUniqueLocation(newLgu, newBrgy, exceptId: before.id);
    }
    await db.writeTransaction((tx) async {
      await _update(tx, 'locations', before.id, {
        'lgu': newLgu,
        'barangay': newBrgy,
        'latitude': latitude,
        'longitude': longitude,
      });
      await _log(tx,
          action: 'UPDATE',
          entityType: 'Location',
          entityId: before.id,
          details: {'lgu': newLgu, 'barangay': newBrgy, 'latitude': latitude, 'longitude': longitude});
    });
  }

  /// Deleting cascades to the barangay's puroks and officers in Supabase, so it is only
  /// allowed once no household or member is registered under it.
  Future<void> deleteLocation(Location location) async {
    if (location.inUse) {
      throw Exception('Cannot delete ${location.barangay}: ${location.householdCount} households and '
          '${location.memberCount} members are registered under it.');
    }
    await db.writeTransaction((tx) async {
      // Mirror the Supabase ON DELETE CASCADE locally; the server applies it on upload.
      await tx.execute('DELETE FROM officers WHERE location_id = ?', [location.id]);
      await tx.execute('DELETE FROM puroks WHERE location_id = ?', [location.id]);
      await tx.execute('DELETE FROM locations WHERE id = ?', [location.id]);
      await _log(tx,
          action: 'DELETE',
          entityType: 'Location',
          entityId: location.id,
          details: {'lgu': location.lgu, 'barangay': location.barangay});
    });
  }

  /// Households and members assigned to a purok.
  Future<({int households, int members})> purokUsage(String purokId) async {
    final row = await db.get(
      'SELECT (SELECT COUNT(*) FROM households WHERE purok_id = ?) AS h, '
      '(SELECT COUNT(*) FROM family_members WHERE purok_id = ?) AS m',
      [purokId, purokId],
    );
    return (households: row['h'] as int, members: row['m'] as int);
  }

  Future<void> _checkUniquePurok(String locationId, String name, {String? exceptId}) async {
    final dup = await db.getOptional(
      "SELECT id FROM puroks WHERE location_id = ? AND ${_n('name')} = ? AND id != ?",
      [locationId, name.trim().toUpperCase(), exceptId ?? ''],
    );
    if (dup != null) throw Exception('Purok "${name.trim()}" already exists in this barangay.');
  }

  Future<void> createPurok(String locationId, String name) async {
    if (name.trim().isEmpty) throw Exception('Purok name is required.');
    await _checkUniquePurok(locationId, name);
    final id = uuid.v4();
    await db.writeTransaction((tx) async {
      await _insert(tx, 'puroks', {'id': id, 'location_id': locationId, 'name': name.trim()});
      await _log(tx,
          action: 'CREATE',
          entityType: 'Purok',
          entityId: id,
          details: {'name': name.trim(), 'location_id': locationId});
    });
  }

  /// Renaming also updates the purok name stored as text on its households and members.
  Future<void> renamePurok(String locationId, String purokId, String name) async {
    if (name.trim().isEmpty) throw Exception('Purok name is required.');
    await _checkUniquePurok(locationId, name, exceptId: purokId);
    final usage = await purokUsage(purokId);
    await db.writeTransaction((tx) async {
      await _update(tx, 'puroks', purokId, {'name': name.trim()});
      await tx.execute('UPDATE households SET purok = ? WHERE purok_id = ?', [name.trim(), purokId]);
      await tx.execute('UPDATE family_members SET purok = ? WHERE purok_id = ?', [name.trim(), purokId]);
      await _log(tx,
          action: 'UPDATE',
          entityType: 'Purok',
          entityId: purokId,
          details: {'name': name.trim(), 'households': usage.households, 'members': usage.members});
    });
  }

  Future<void> deletePurok(String purokId, String name) async {
    final usage = await purokUsage(purokId);
    if (usage.households > 0 || usage.members > 0) {
      throw Exception(
          'Cannot delete: ${usage.households} households and ${usage.members} members are assigned to this purok.');
    }
    await db.writeTransaction((tx) async {
      await tx.execute('DELETE FROM officers WHERE purok_id = ?', [purokId]);
      await tx.execute('DELETE FROM puroks WHERE id = ?', [purokId]);
      await _log(tx, action: 'DELETE', entityType: 'Purok', entityId: purokId, details: {'name': name});
    });
  }

  // ==========================================
  // Organization Structure (Officers)
  // ==========================================
  /// Officers of one barangay: its federation officers and those of every purok in it.
  Future<List<Officer>> getOfficers(String locationId) async {
    final rows = await _rows('''
      SELECT o.*,
        TRIM(COALESCE(m.lastname, '') || ', ' || COALESCE(m.firstname, '') || ' ' || COALESCE(m.middlename, '')) AS member_name,
        m.contact_number,
        p.name AS purok_name
      FROM officers o
      LEFT JOIN family_members m ON m.id = o.member_id
      LEFT JOIN puroks p ON p.id = o.purok_id
      WHERE o.location_id = ?
      ORDER BY o.created_at
    ''', [locationId]);
    return rows.map(Officer.fromJson).toList();
  }

  /// Members registered in [location] (and in [purokId], when given) whose name matches [query].
  Future<List<FamilyMember>> searchMembersForOfficer(Location location, {String? purokId, String query = ''}) async {
    final params = <Object?>[location.lgu.trim().toUpperCase(), location.barangay.trim().toUpperCase()];
    var where = "${_n('lgu')} = ? AND ${_n('barangay')} = ?";
    if (purokId != null) {
      where += ' AND purok_id = ?';
      params.add(purokId);
    }
    if (query.trim().isNotEmpty) {
      final q = '%${_escapeLike(query)}%';
      where += r" AND (firstname LIKE ? ESCAPE '\' OR lastname LIKE ? ESCAPE '\')";
      params.addAll([q, q]);
    }
    final rows = await _rows('SELECT * FROM family_members WHERE $where ORDER BY lastname, firstname LIMIT 30', params);
    return rows.map(FamilyMember.fromJson).toList();
  }

  /// Inserts or updates an officer, enforcing the Supabase constraints locally first: a change
  /// that violates them would be discarded on upload and the edit silently lost.
  Future<void> saveOfficer(Officer officer, {required bool isNew}) async {
    if (!OfficerPositions.all.contains(officer.position)) {
      throw Exception('Unknown position "${officer.position}".');
    }
    if (officer.memberId.isEmpty) throw Exception('Select the member who holds this position.');
    final isPurok = officer.level == Officer.levelPurok;
    if (isPurok && officer.purokId == null) throw Exception('Purok officers need a purok.');
    if (!isPurok && officer.purokId != null) throw Exception('Barangay officers cannot have a purok.');

    if (OfficerPositions.unique.contains(officer.position)) {
      final taken = await db.getOptional(
        isPurok
            ? "SELECT id FROM officers WHERE level = 'purok' AND purok_id = ? AND position = ? AND id != ?"
            : "SELECT id FROM officers WHERE level = 'barangay' AND location_id = ? AND position = ? AND id != ?",
        [isPurok ? officer.purokId : officer.locationId, officer.position, officer.id],
      );
      if (taken != null) {
        throw Exception('The ${officer.position} position is already filled. Remove the current holder first.');
      }
    }

    final now = _now();
    await db.writeTransaction((tx) async {
      final row = {...officer.toJson(), 'updated_at': now};
      if (isNew) {
        await _insert(tx, 'officers', {...row, 'created_at': now});
      } else {
        row.remove('created_at');
        await _update(tx, 'officers', officer.id, row);
      }
      await _log(
        tx,
        action: isNew ? 'ASSIGN_OFFICER' : 'UPDATE_OFFICER',
        entityType: 'Officer',
        entityId: officer.id,
        details: {
          'position': officer.position,
          'level': officer.level,
          'location_id': officer.locationId,
          'purok_id': officer.purokId,
          'member_id': officer.memberId,
        },
      );
    });
  }

  Future<void> deleteOfficer(Officer officer) async {
    await db.writeTransaction((tx) async {
      await tx.execute('DELETE FROM officers WHERE id = ?', [officer.id]);
      await _log(tx,
          action: 'REMOVE_OFFICER',
          entityType: 'Officer',
          entityId: officer.id,
          details: {'position': officer.position, 'level': officer.level, 'member': officer.memberName});
    });
  }

  // ==========================================
  // Dashboard Aggregates
  // ==========================================
  Future<Map<String, dynamic>> getDashboardMetrics() async {
    final row = await db.get('''
      SELECT
        (SELECT COUNT(*) FROM households) AS total_households,
        (SELECT COUNT(*) FROM family_members) AS registered_members,
        (SELECT COUNT(*) FROM family_members WHERE is_cooperative_member = 1) AS coop_members,
        (SELECT COUNT(*) FROM family_members WHERE is_voter = 1) AS total_voters,
        (SELECT COALESCE(SUM(amount), 0) FROM dues_payments WHERE COALESCE(status, 'completed') != 'void') AS total_collections
    ''');
    return {
      'totalHouseholds': row['total_households'] as int,
      'registeredMembers': row['registered_members'] as int,
      'coopMembers': row['coop_members'] as int,
      'totalVoters': row['total_voters'] as int,
      'totalCollections': (row['total_collections'] as num).toDouble(),
    };
  }

  /// Household, member and voter counts per barangay, including `locations` rows with no data yet.
  /// Groups on the raw columns so the `lgu_brgy` indexes are used, then merges spelling variants
  /// in Dart with the same case- and space-insensitive match as [getLocationsAdmin].
  Future<List<BarangayStat>> getBarangayReportStats() async {
    final results = await Future.wait([
      _rows('SELECT lgu, barangay FROM locations'),
      _rows('SELECT lgu, barangay, COUNT(*) AS n FROM households GROUP BY lgu, barangay'),
      _rows('SELECT lgu, barangay, COUNT(*) AS n, SUM(is_voter = 1) AS v FROM family_members GROUP BY lgu, barangay'),
    ]);

    final stats = <String, BarangayStat>{};
    void add(Map<String, dynamic> r, {int households = 0, int members = 0, int voters = 0}) {
      final lgu = (r['lgu'] as String? ?? '').trim().toUpperCase();
      var barangay = (r['barangay'] as String? ?? '').trim().toUpperCase();
      if (barangay.isEmpty) barangay = '(UNASSIGNED)';
      final key = '$lgu|$barangay';
      final row = BarangayStat(lgu: lgu, barangay: barangay, households: households, members: members, voters: voters);
      stats[key] = stats[key] == null ? row : stats[key]! + row;
    }

    for (final r in results[0]) {
      add(r);
    }
    for (final r in results[1]) {
      add(r, households: r['n'] as int);
    }
    for (final r in results[2]) {
      add(r, members: r['n'] as int, voters: (r['v'] as num? ?? 0).toInt());
    }
    return stats.values.toList()
      ..sort((a, b) {
        final c = a.lgu.compareTo(b.lgu);
        return c != 0 ? c : a.barangay.compareTo(b.barangay);
      });
  }
}
