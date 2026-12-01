import 'dart:async';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';
import '../core/design_system.dart';
import '../core/motion.dart';
import '../core/dues_math.dart';
import '../core/geo.dart';
import '../core/image_compress.dart';
import '../models/models.dart';
import '../providers/auth_provider.dart';
import '../providers/dues_provider.dart';
import '../providers/member_provider.dart';
import '../providers/voter_provider.dart';
import '../core/ph_time.dart';
import 'form_fields.dart';
import 'household_view_dialog.dart';
import 'voter_blocklist_dialog.dart';

enum MemberFormStep {
  encodingSet, // Step 0: LGU / barangay / purok shared by the batch being encoded
  voterSearch, // Step 1: Find Voter Record (Screenshot 2)
  memberForm, // Step 2: Complete Intake Form (Screenshot 3 & 4)
}

class MemberFormDialog extends ConsumerStatefulWidget {
  final FamilyMember? existing;
  final Household? presetHousehold;

  const MemberFormDialog({
    super.key,
    this.existing,
    this.presetHousehold,
  });

  @override
  ConsumerState<MemberFormDialog> createState() => _MemberFormDialogState();
}

class DependentMemberData {
  final TextEditingController lastNameCtrl;
  final TextEditingController firstNameCtrl;
  final TextEditingController middleNameCtrl;
  final TextEditingController contactCtrl;
  final TextEditingController phicNoCtrl;
  DateTime? birthDate;
  String? suffix; // JR., SR., III, … (saved as `extension`)
  // Used to scroll this row back into view after a voter search
  final GlobalKey cardKey = GlobalKey();
  // Rows added by the keyboard shortcut start with the cursor here (last name is prefilled)
  final FocusNode lastNameFocus = FocusNode();
  final FocusNode firstNameFocus = FocusNode();
  final FocusNode phicNoFocus = FocusNode();
  final FocusNode birthDateFocus = FocusNode();
  final Set<String> sectors = {'General'};
  String? yearLevel;
  String? gender; // 'Male' / 'Female'
  String? religion; // a [memberReligions] entry, or [religionOther]
  final TextEditingController religionOtherCtrl = TextEditingController();
  bool trucareMember = false;
  bool phicMember = false;

  // True when Senior Citizen was ticked by the birthday rule rather than by hand
  bool seniorAutoSet = false;

  // Voter-registry match check for this row
  Timer? matchDebounce;
  List<VoterSearchResult> possibleMatches = [];
  bool fromVoterRecord = false;
  // The voter picked for this row from the voter search, to check the blocklist
  VoterSearchResult? pickedVoter;
  String? get voterId => pickedVoter?.id;

  // TROPA members already encoded who may be this person, and the ones the encoder said are not
  List<Map<String, dynamic>> encodedMatches = [];
  final Set<String> encodedDismissed = {};

  // Layout: folded into a one-line summary, and whether the optional fields are shown
  bool expanded = true;
  bool showMore = false;

  // Birthday box holds a complete but out-of-range date (checked even while the row is folded)
  bool birthdayInvalid = false;

  DependentMemberData({
    String lastName = '',
    String firstName = '',
    String middleName = '',
    String contact = '',
  })  : lastNameCtrl = TextEditingController(text: lastName),
        firstNameCtrl = TextEditingController(text: firstName),
        middleNameCtrl = TextEditingController(text: middleName),
        contactCtrl = TextEditingController(text: contact),
        phicNoCtrl = TextEditingController();

  void dispose() {
    lastNameCtrl.dispose();
    firstNameCtrl.dispose();
    middleNameCtrl.dispose();
    contactCtrl.dispose();
    phicNoCtrl.dispose();
    religionOtherCtrl.dispose();
    lastNameFocus.dispose();
    firstNameFocus.dispose();
    phicNoFocus.dispose();
    birthDateFocus.dispose();
    matchDebounce?.cancel();
  }
}

class _MemberFormDialogState extends ConsumerState<MemberFormDialog> {
  final _formKey = GlobalKey<FormState>();

  // Current Step Flow
  late MemberFormStep _currentStep;

  // STEP 1: Voter Search Controls
  final _searchLastNameCtrl = TextEditingController();
  final _searchFirstNameCtrl = TextEditingController();
  final _searchMiddleNameCtrl = TextEditingController();
  String _searchLgu = 'All LGUs';
  String _searchBarangay = 'All Barangays';
  Timer? _searchDebounce;

  List<VoterSearchResult> _searchResults = [];
  // Result picked with the arrow keys while typing in the search fields; Enter selects it.
  int? _highlightedResult;
  final _highlightedResultKey = GlobalKey();
  bool _isSearching = false;
  bool _searchPerformed = false;
  VoterSearchResult? _selectedVoter;
  // When set, a voter picked in Step 1 fills this household-member row instead of the primary member
  int? _voterSearchDependentIndex;
  // The voter search was opened from the filled-in form, so closing it returns there instead of closing the dialog
  bool _searchFromForm = false;

  // Manual entry: voter records that match the typed name, offered for review
  Timer? _matchDebounce;
  List<VoterSearchResult> _possibleMatches = [];

  // New members: TROPA members already encoded in the barangay who may be the same person, checked
  // while encoding (see _scheduleEncodedCheck) so a duplicate is caught before the whole form is filled
  Timer? _encodedDebounce;
  String _encodedSig = '';

  // Blocklist (Tropa Finder HOLD) entries for the voters on screen: search results, the picked voter
  // and household members picked from the voter search. Keyed by `voters.id`.
  Map<String, VoterFlag> _blocklist = {};
  String _blocklistSig = '';
  List<Map<String, dynamic>> _encodedMatches = [];
  final Set<String> _encodedDismissed = {};

  // STEP 2: Member Form Controls
  final _lastNameCtrl = TextEditingController();
  final _firstNameCtrl = TextEditingController();
  final _middleNameCtrl = TextEditingController();
  String? _suffix; // JR., SR., III, … (saved as `extension`)
  final _contactCtrl = TextEditingController();
  final _phicNoCtrl = TextEditingController();

  DateTime? _birthDate;
  // Focused after a voter is picked so the birthday can be typed straight away
  final _birthDateFocus = FocusNode();
  // Ticking PhilHealth moves the cursor into the PHIC No. box
  final _phicNoFocus = FocusNode();
  final _lastNameFocus = FocusNode();
  // Not shown in the form: saved as the barangay starting month, else today (corrected later in Dues)
  DateTime? _membershipDate = phToday();

  // Sectors
  final Set<String> _selectedSectors = {'General'};
  // True when Senior Citizen was ticked by the birthday rule rather than by hand
  bool _seniorAutoChecked = false;
  String? _yearLevel;
  String? _gender; // 'Male' / 'Female', required
  static const _genders = ['Male', 'Female'];
  static const _yearLevels = ['Elementary', 'High School', 'College'];
  // Optional; the choices are [memberReligions], anything else goes in the "Other…" box.
  static const _religions = memberReligions;
  String? _religion;
  final _religionOtherCtrl = TextEditingController();
  final List<String> _sectorOptions = [
    'General',
    'Youth',
    'Student',
    'Senior Citizen',
    'PWD',
    'LGBTQ+',
    'Solo Parent',
    'Indigenous People',
  ];

  // Affiliations
  bool _trucareMember = false;
  bool _phicMember = false;

  // Household & Location
  Household? _selectedHousehold;
  String _lgu = '';
  String _barangay = '';
  String _purok = '';
  // A pre-filled purok (e.g. from the voter record) that was cleared because this barangay's purok list lacks it
  String? _unlistedPurok;
  String? _purokId;
  // The location above was confirmed in the encoding-set step and is shared by every member added here
  bool _locationSet = false;
  MemberFormStep? _returnStepAfterSet;
  final _setFormKey = GlobalKey<FormState>();

  // Status & Qualifications
  String _listingStatus = 'TROPA MEMBER';
  bool _isHouseholdLeader = false;
  // Registered voter = a record from the `voters` table was selected (read-only in the form)
  bool _isVoter = false;

  // Dependent Members
  final List<DependentMemberData> _dependentMembers = [];

  // Avatar Upload
  Uint8List? _avatarBytes;
  String? _avatarName;
  bool _isUploadingPhoto = false;
  bool _isSaving = false;
  // Last member saved in this dialog; returned on close so the caller (e.g. household view) refreshes
  FamilyMember? _savedMember;

  // Layout state
  bool _sidebarVisible = false; // summary panel, only on wide screens

  // LGU / barangay options come from the distinct values in the `locations` table
  List<LocationOption> get _locations => ref.read(locationsProvider).valueOrNull ?? const [];

  List<String> get _lgus => ({
        for (final l in _locations)
          if (l.lgu.isNotEmpty) l.lgu
      }).toList()
        ..sort();

  List<String> _barangaysFor(String lgu) => ({
        for (final l in _locations)
          if (l.barangay.isNotEmpty && (lgu.isEmpty || lgu == 'All LGUs' || l.lgu == lgu)) l.barangay
      }).toList()
        ..sort();

  /// Keeps a saved/pre-filled value selectable even if it isn't (yet) in the loaded options.
  List<String> _withCurrent(List<String> options, String current) =>
      current.isEmpty || options.contains(current) ? options : [current, ...options];

  /// `locations.id` for the selected LGU + barangay; puroks hang off this id.
  String? get _locationId {
    if (_lgu.isEmpty || _barangay.isEmpty) return null;
    for (final l in _locations) {
      if (l.lgu == _lgu && l.barangay == _barangay && l.id.isNotEmpty) return l.id;
    }
    return null;
  }

  /// The purok id to save: the one picked, or a lookup by name for pre-filled puroks.
  String? get _resolvedPurokId {
    if (_purokId != null || _purok.isEmpty) return _purokId;
    final locationId = _locationId;
    if (locationId == null) return null;
    for (final p in ref.read(puroksProvider(locationId)).valueOrNull ?? const <({String id, String name})>[]) {
      if (p.name.toUpperCase() == _purok.toUpperCase()) return p.id;
    }
    return null;
  }

  /// Age in whole years as of today.
  static int _ageOn(DateTime birth) {
    final now = phToday();
    var age = now.year - birth.year;
    if (now.month < birth.month || (now.month == birth.month && now.day < birth.day)) age--;
    return age;
  }

  /// Ticks Senior Citizen at 60+; unticks it below 60 only if it was ticked automatically.
  void _applySeniorRule() {
    if (_birthDate == null) return;
    final isSenior = _ageOn(_birthDate!) >= 60;
    if (isSenior && !_selectedSectors.contains('Senior Citizen')) {
      _selectedSectors.add('Senior Citizen');
      _seniorAutoChecked = true;
    } else if (!isSenior && _seniorAutoChecked) {
      _selectedSectors.remove('Senior Citizen');
      if (_selectedSectors.isEmpty) _selectedSectors.add('General');
      _seniorAutoChecked = false;
    }
  }

  void _applyDependentSeniorRule(DependentMemberData dep) {
    if (dep.birthDate == null) return;
    final isSenior = _ageOn(dep.birthDate!) >= 60;
    if (isSenior && !dep.sectors.contains('Senior Citizen')) {
      dep.sectors.add('Senior Citizen');
      dep.seniorAutoSet = true;
    } else if (!isSenior && dep.seniorAutoSet) {
      dep.sectors.remove('Senior Citizen');
      if (dep.sectors.isEmpty) dep.sectors.add('General');
      dep.seniorAutoSet = false;
    }
  }

  /// Manual sector tick/untick on a household member row (at least one sector stays selected).
  void _setDependentSector(DependentMemberData dep, String sector, bool selected) {
    setState(() {
      if (selected) {
        dep.sectors.add(sector);
      } else if (dep.sectors.length > 1) {
        dep.sectors.remove(sector);
      }
      if (sector == 'Senior Citizen') dep.seniorAutoSet = false;
      if (!dep.sectors.contains('Student')) dep.yearLevel = null;
    });
  }

  /// Manual sector tick/untick on the main member (at least one sector stays selected).
  void _setSector(String sector, bool selected) {
    setState(() {
      if (selected) {
        _selectedSectors.add(sector);
      } else if (_selectedSectors.length > 1) {
        _selectedSectors.remove(sector);
      }
      if (sector == 'Senior Citizen') _seniorAutoChecked = false;
      if (!_selectedSectors.contains('Student')) _yearLevel = null;
    });
  }

  /// Sectors are stored as one comma list (e.g. "Student, PWD"), in checkbox order.
  /// "General" is only kept when nothing more specific is ticked.
  String _joinSectors(Set<String> selected) {
    final specific = _sectorOptions.where((o) => o != 'General' && selected.contains(o)).toList();
    return specific.isEmpty ? 'General' : specific.join(', ');
  }

  /// Reverse of [_joinSectors]; tolerates older single-value rows.
  Set<String> _splitSectors(String? stored) {
    final parts = (stored ?? '').split(',').map((p) => p.trim()).where((p) => p.isNotEmpty).toSet();
    return parts.isEmpty ? {'General'} : parts;
  }

  @override
  void initState() {
    super.initState();
    _selectedHousehold = widget.presetHousehold;

    if (widget.existing != null) {
      // Direct Edit Mode: bypass search
      _currentStep = MemberFormStep.memberForm;
      final e = widget.existing!;
      _lastNameCtrl.text = e.lastname;
      _firstNameCtrl.text = e.firstname;
      _middleNameCtrl.text = e.middlename ?? '';
      _suffix = normalizeSuffix(e.extension) ?? _blankToNull(e.extension?.trim().toUpperCase());
      _contactCtrl.text = _displayContact(e.contactNumber);
      _phicNoCtrl.text = _formatPhic(e.phicNo ?? '');
      _birthDate = e.birthDate;
      _membershipDate = e.membershipDate ?? phToday();
      _selectedSectors
        ..clear()
        ..addAll(_splitSectors(e.sector));
      _yearLevel = e.yearLevel;
      _gender = _genders.contains(e.gender) ? e.gender : null;
      _religion = _religionChoice(e.religion, _religionOtherCtrl);
      _trucareMember = e.trucareMember ?? false;
      _phicMember = e.phicMember ?? false;
      _lgu = e.lgu.trim().toUpperCase();
      _barangay = e.barangay.trim().toUpperCase();
      _purok = e.purok.trim();
      _purokId = e.purokId;
      _listingStatus = (e.listingStatus == null || e.listingStatus == 'MEMBER' || e.listingStatus == 'COOP')
          ? 'TROPA MEMBER'
          : e.listingStatus!;
      _isHouseholdLeader = e.isHouseholdLeader;
      _isVoter = e.isVoter;
    } else {
      // New Member Registration: pick the encoding set first, then search (a household already fixes the location)
      _currentStep = widget.presetHousehold == null ? MemberFormStep.encodingSet : MemberFormStep.voterSearch;
      if (widget.presetHousehold != null) {
        _lgu = widget.presetHousehold!.lgu.trim().toUpperCase();
        _barangay = widget.presetHousehold!.barangay.trim().toUpperCase();
        _purok = widget.presetHousehold!.purok.trim();
        _purokId = widget.presetHousehold!.purokId;
      }
    }

    for (final c in [_lastNameCtrl, _firstNameCtrl, _middleNameCtrl]) {
      c.addListener(_onPrimaryNameChanged);
    }

    _loadHouseholds();
    HardwareKeyboard.instance.addHandler(_onDialogKey);
  }

  void _onPrimaryNameChanged() {
    // Household name, sidebar and summaries all reflect the typed name
    if (mounted) setState(() {});
    _scheduleMatchCheck();
  }

  /// Only new, manually-entered members are checked against the voter registry.
  bool get _shouldCheckMatches =>
      widget.existing == null && _selectedVoter == null && _currentStep == MemberFormStep.memberForm;

  void _scheduleMatchCheck() {
    _matchDebounce?.cancel();
    if (!_shouldCheckMatches) return;
    _matchDebounce = Timer(const Duration(milliseconds: 500), _checkPossibleMatches);
  }

  Future<void> _checkPossibleMatches() async {
    final lastName = _lastNameCtrl.text.trim();
    final firstName = _firstNameCtrl.text.trim();
    final middleName = _middleNameCtrl.text.trim();
    if (lastName.isEmpty || firstName.isEmpty) {
      if (_possibleMatches.isNotEmpty && mounted) setState(() => _possibleMatches = []);
      return;
    }

    try {
      final results = await ref.read(supabaseServiceProvider).searchVoterRegistry(
            lastName: lastName,
            firstName: firstName,
            middleName: middleName.isNotEmpty ? middleName : null,
          );
      // Drop the result if the user kept typing or picked a voter meanwhile
      final unchanged = lastName == _lastNameCtrl.text.trim() &&
          firstName == _firstNameCtrl.text.trim() &&
          middleName == _middleNameCtrl.text.trim();
      if (mounted && unchanged && _shouldCheckMatches) {
        setState(() => _possibleMatches = results);
      }
    } catch (_) {}
  }

  void _reviewPossibleMatches() {
    _searchDebounce?.cancel();
    setState(() {
      _voterSearchDependentIndex = null;
      _searchLastNameCtrl.text = _lastNameCtrl.text.trim();
      _searchFirstNameCtrl.text = _firstNameCtrl.text.trim();
      _searchMiddleNameCtrl.text = _middleNameCtrl.text.trim();
      _searchLgu = 'All LGUs';
      _searchBarangay = 'All Barangays';
      _searchResults = _possibleMatches;
      _searchPerformed = true;
      _isSearching = false;
      _searchFromForm = true;
      _currentStep = MemberFormStep.voterSearch;
    });
  }

  /// Household name for a new household led by this member: "LASTNAME, FIRSTNAME MIDDLENAME SUFFIX FAMILY".
  String get _generatedHouseholdName => Household.familyNameFor(
      lastname: _lastNameCtrl.text,
      firstname: _firstNameCtrl.text,
      middlename: _middleNameCtrl.text,
      suffix: _suffix);

  /// A new household is created on save only for a new leader who isn't already attached to one.
  /// Opened from a household's "Add TROPA Member": the member joins that household,
  /// so they can't be its leader and its location is fixed.
  bool get _joiningHousehold => widget.presetHousehold != null && widget.existing == null;

  /// Location can't be changed in the intake form: it follows the household or the encoding set.
  bool get _locationLocked => _joiningHousehold || _locationSet;

  /// A member newly ticked as leader (a new member, or an existing one who wasn't leader) gets a
  /// household of their own, instead of becoming a second leader of the one they're in.
  bool get _createsNewHousehold =>
      _isHouseholdLeader && widget.presetHousehold == null && !(widget.existing?.isHouseholdLeader ?? false);

  /// The household a member who doesn't create one is saved into, or null when there is none.
  String? get _existingHouseholdId => [
        _selectedHousehold?.id,
        widget.existing?.householdId,
        widget.presetHousehold?.id,
      ].firstWhere((id) => id != null && id.isNotEmpty, orElse: () => null);

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _matchDebounce?.cancel();
    _encodedDebounce?.cancel();
    _searchLastNameCtrl.dispose();
    _searchFirstNameCtrl.dispose();
    _searchMiddleNameCtrl.dispose();
    _lastNameCtrl.dispose();
    _birthDateFocus.dispose();
    _phicNoFocus.dispose();
    HardwareKeyboard.instance.removeHandler(_onDialogKey);
    _lastNameFocus.dispose();
    _firstNameCtrl.dispose();
    _middleNameCtrl.dispose();
    _contactCtrl.dispose();
    _phicNoCtrl.dispose();
    _religionOtherCtrl.dispose();
    for (var d in _dependentMembers) {
      d.dispose();
    }
    super.dispose();
  }

  /// In edit mode, look up the member's current household so its name can be shown.
  Future<void> _loadHouseholds() async {
    final householdId = widget.existing?.householdId;
    if (_selectedHousehold != null || householdId == null) return;
    final household = await ref.read(supabaseServiceProvider).getHouseholdById(householdId);
    if (mounted && household != null) setState(() => _selectedHousehold = household);
  }

  void _onSearchFieldChanged() {
    _highlightedResult = null;
    _searchDebounce?.cancel();
    _searchDebounce = Timer(TropaMotion.searchDebounce, () {
      _executeVoterSearch();
    });
  }

  Future<void> _executeVoterSearch() async {
    final lastName = _searchLastNameCtrl.text.trim();
    final firstName = _searchFirstNameCtrl.text.trim();
    final middleName = _searchMiddleNameCtrl.text.trim();

    if (lastName.isEmpty && firstName.isEmpty && middleName.isEmpty) {
      setState(() {
        _searchResults = [];
        _searchPerformed = false;
        _isSearching = false;
      });
      return;
    }

    setState(() {
      _isSearching = true;
      _searchPerformed = true;
    });

    try {
      final service = ref.read(supabaseServiceProvider);
      final results = await service.searchVoterRegistry(
        lastName: lastName.isNotEmpty ? lastName : null,
        firstName: firstName.isNotEmpty ? firstName : null,
        middleName: middleName.isNotEmpty ? middleName : null,
        lgu: _searchLgu,
        barangay: _searchBarangay != 'All Barangays' ? _searchBarangay : null,
      );

      if (mounted) {
        setState(() {
          _searchResults = results;
          _highlightedResult = null;
          _isSearching = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _searchResults = [];
          _isSearching = false;
        });
      }
    }
  }

  /// Arrow Down/Up move the highlight through the voter results without leaving the search fields.
  KeyEventResult _onSearchFieldKey(FocusNode _, KeyEvent event) {
    if (event is KeyUpEvent || _searchResults.isEmpty) return KeyEventResult.ignored;
    final current = _highlightedResult != null && _highlightedResult! < _searchResults.length ? _highlightedResult : null;
    final down = event.logicalKey == LogicalKeyboardKey.arrowDown;
    if (!down && event.logicalKey != LogicalKeyboardKey.arrowUp) return KeyEventResult.ignored;
    if (!down && current == null) return KeyEventResult.ignored;
    setState(() => _highlightedResult = down
        ? (current == null ? 0 : (current + 1).clamp(0, _searchResults.length - 1))
        : (current! == 0 ? null : current - 1));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final row = _highlightedResultKey.currentContext;
      if (row == null) return;
      Scrollable.ensureVisible(
        row,
        duration: const Duration(milliseconds: 120),
        alignmentPolicy: down ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    });
    return KeyEventResult.handled;
  }

  void _selectHighlightedResult() {
    final i = _highlightedResult;
    if (i != null && i < _searchResults.length) _selectVoterAndProceed(_searchResults[i]);
  }

  Widget _searchResultRow(int idx, Color primaryCol, Widget child) {
    final highlighted = idx == _highlightedResult;
    return Container(
      key: highlighted ? _highlightedResultKey : null,
      decoration: BoxDecoration(
        color: highlighted ? primaryCol.withValues(alpha: 0.10) : null,
        border: Border(left: BorderSide(color: highlighted ? primaryCol : Colors.transparent, width: 3)),
      ),
      child: child,
    );
  }

  void _selectVoterAndProceed(VoterSearchResult voter) {
    final depIndex = _voterSearchDependentIndex;
    if (depIndex != null && depIndex < _dependentMembers.length) {
      final dep = _dependentMembers[depIndex];
      dep.fromVoterRecord = true;
      dep.pickedVoter = voter;
      dep.matchDebounce?.cancel();
      setState(() {
        dep.possibleMatches = [];
        dep.lastNameCtrl.text = voter.lastName;
        dep.firstNameCtrl.text = voter.firstName;
        dep.middleNameCtrl.text = voter.middleName ?? '';
        dep.suffix = normalizeSuffix(voter.ext);
        dep.contactCtrl.text = _displayContact(voter.contactNumber);
        dep.phicNoCtrl.text = _formatPhic(voter.phicNo ?? '');
        if (voter.birthDate != null) dep.birthDate = DateTime.tryParse(voter.birthDate!);
        if (voter.sector != null && voter.sector!.isNotEmpty) {
          dep.sectors
            ..clear()
            ..addAll(_splitSectors(voter.sector));
        }
        _applyDependentSeniorRule(dep);
        dep.expanded = true; // so its Birthday field is there to focus
        _voterSearchDependentIndex = null;
        _currentStep = MemberFormStep.memberForm;
      });
      // Voter records rarely carry a birthday, so encoding continues there
      _revealDependent(dep, focus: dep.birthDateFocus);
      return;
    }

    _matchDebounce?.cancel();
    setState(() {
      _selectedVoter = voter;
      _possibleMatches = [];

      // Populate personal info
      _lastNameCtrl.text = voter.lastName;
      _firstNameCtrl.text = voter.firstName;
      _middleNameCtrl.text = voter.middleName ?? '';
      _suffix = normalizeSuffix(voter.ext);
      _contactCtrl.text = _displayContact(voter.contactNumber);
      _phicNoCtrl.text = _formatPhic(voter.phicNo ?? '');

      if (voter.birthDate != null) {
        _birthDate = DateTime.tryParse(voter.birthDate!);
      }

      if (voter.sector != null && voter.sector!.isNotEmpty) {
        _selectedSectors
          ..clear()
          ..addAll(_splitSectors(voter.sector));
      }
      _seniorAutoChecked = false;
      _applySeniorRule();

      // Affiliations are always confirmed manually during intake
      _trucareMember = false;
      _phicMember = false;

      // Location (kept as the household's when joining one)
      if (!_locationLocked) {
        if (voter.lgu.trim().isNotEmpty) {
          _lgu = voter.lgu.trim().toUpperCase();
        }
        if (voter.barangay.trim().isNotEmpty) {
          _barangay = voter.barangay.trim().toUpperCase();
        }
        if (voter.purok != null && voter.purok!.trim().isNotEmpty) {
          _purok = voter.purok!.trim();
          _purokId = null;
        }
      }

      // Status
      _listingStatus = (voter.status.toUpperCase() == 'MEMBER' || voter.status.toUpperCase() == 'COOP')
          ? 'TROPA MEMBER'
          : voter.status;
      _isVoter = true; // picked from the voters table

      // Proceed to Step 2
      _currentStep = MemberFormStep.memberForm;
    });
    // Voter records rarely carry a birthday, so encoding continues there
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _birthDateFocus.requestFocus();
    });
  }

  void _skipToManualForm() {
    final depIndex = _voterSearchDependentIndex;
    final dep = depIndex != null && depIndex < _dependentMembers.length ? _dependentMembers[depIndex] : null;
    // Manual entry starts at Last Name
    if (dep != null) {
      dep.expanded = true;
      _revealDependent(dep, focus: dep.lastNameFocus);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _lastNameFocus.requestFocus();
      });
    }
    setState(() {
      // Searching for a household member: just return to the form, keep the primary voter
      if (_voterSearchDependentIndex == null) {
        _selectedVoter = null;
        if (widget.existing == null) _isVoter = false;
      }
      _voterSearchDependentIndex = null;
      _currentStep = MemberFormStep.memberForm;
    });
    _scheduleMatchCheck();
  }

  /// Leaves a voter search opened from the form without picking anyone, keeping everything already entered.
  void _closeSearchToForm() {
    final depIndex = _voterSearchDependentIndex;
    if (depIndex != null && depIndex < _dependentMembers.length) _revealDependent(_dependentMembers[depIndex]);
    _searchDebounce?.cancel();
    setState(() {
      _voterSearchDependentIndex = null;
      _searchFromForm = false;
      _currentStep = MemberFormStep.memberForm;
    });
  }

  /// After returning from a household-member voter search, bring that member's whole card into view.
  /// [focus] is focused only once the scroll has finished: focusing a field earlier scrolls just far
  /// enough to show that one field, which cuts the card off at the bottom of the form.
  void _revealDependent(DependentMemberData dep, {FocusNode? focus}) {
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final ctx = dep.cardKey.currentContext;
      if (ctx != null && ctx.mounted) {
        await Scrollable.ensureVisible(ctx, alignment: 0.05, duration: const Duration(milliseconds: 250));
      }
      if (focus != null && mounted && _dependentMembers.contains(dep)) focus.requestFocus();
    });
  }

  void _searchVoterForDependent(int index) {
    final dep = _dependentMembers[index];
    _searchDebounce?.cancel();
    setState(() {
      _voterSearchDependentIndex = index;
      _searchLastNameCtrl.text = dep.lastNameCtrl.text.trim();
      _searchFirstNameCtrl.text = dep.firstNameCtrl.text.trim();
      _searchMiddleNameCtrl.text = dep.middleNameCtrl.text.trim();
      _searchResults = [];
      _searchPerformed = false;
      _searchFromForm = true;
      _currentStep = MemberFormStep.voterSearch;
    });
    _executeVoterSearch();
  }

  /// Opens the encoding-set step; confirming it returns to the step it was opened from.
  void _changeEncodingSet() {
    _searchDebounce?.cancel();
    setState(() {
      _returnStepAfterSet = _currentStep;
      _locationSet = false;
      _searchFromForm = false;
      _currentStep = MemberFormStep.encodingSet;
    });
  }

  void _confirmEncodingSet() {
    if (_setFormKey.currentState?.validate() != true) return;
    setState(() {
      _locationSet = true;
      _currentStep = _returnStepAfterSet ?? MemberFormStep.voterSearch;
      _returnStepAfterSet = null;
    });
  }

  void _backToSearch() {
    setState(() {
      _searchFromForm = true;
      _currentStep = MemberFormStep.voterSearch;
    });
  }

  void _addDependentRow() {
    final dep = DependentMemberData();
    // Household members usually share the family name: start from the leader's, else the last member added
    final lastName = _lastNameCtrl.text.trim().isNotEmpty
        ? _lastNameCtrl.text.trim()
        : (_dependentMembers.isNotEmpty ? _dependentMembers.last.lastNameCtrl.text.trim() : '');
    dep.lastNameCtrl.text = lastName.toUpperCase();
    for (final c in [dep.lastNameCtrl, dep.firstNameCtrl, dep.middleNameCtrl]) {
      c.addListener(() {
        _scheduleDependentMatchCheck(dep);
        if (mounted) setState(() {}); // keeps the folded summary and sidebar current
      });
    }
    setState(() {
      for (final d in _dependentMembers) {
        d.expanded = false;
      }
      _dependentMembers.add(dep);
    });
  }

  /// Ctrl/Cmd+Shift+A: add a household member row, scroll to it and start typing its first name.
  void _addDependentRowFromShortcut() {
    if (_currentStep != MemberFormStep.memberForm || !_isHouseholdLeader) return;
    _addDependentRow();
    final dep = _dependentMembers.last;
    _revealDependent(dep, focus: dep.firstNameFocus);
  }

  void _scheduleDependentMatchCheck(DependentMemberData dep) {
    dep.matchDebounce?.cancel();
    if (dep.fromVoterRecord) return;
    dep.matchDebounce = Timer(const Duration(milliseconds: 500), () => _checkDependentMatches(dep));
  }

  Future<void> _checkDependentMatches(DependentMemberData dep) async {
    final lastName = dep.lastNameCtrl.text.trim();
    final firstName = dep.firstNameCtrl.text.trim();
    final middleName = dep.middleNameCtrl.text.trim();
    if (lastName.isEmpty || firstName.isEmpty) {
      if (dep.possibleMatches.isNotEmpty && mounted) setState(() => dep.possibleMatches = []);
      return;
    }

    try {
      final results = await ref.read(supabaseServiceProvider).searchVoterRegistry(
            lastName: lastName,
            firstName: firstName,
            middleName: middleName.isNotEmpty ? middleName : null,
          );
      final stillThere = _dependentMembers.contains(dep);
      final unchanged = lastName == dep.lastNameCtrl.text.trim() &&
          firstName == dep.firstNameCtrl.text.trim() &&
          middleName == dep.middleNameCtrl.text.trim();
      if (mounted && stillThere && unchanged && !dep.fromVoterRecord) {
        setState(() => dep.possibleMatches = results);
      }
    } catch (_) {}
  }

  void _reviewDependentMatches(DependentMemberData dep) {
    final index = _dependentMembers.indexOf(dep);
    if (index < 0 || dep.possibleMatches.isEmpty) return;
    _searchDebounce?.cancel();
    setState(() {
      _voterSearchDependentIndex = index;
      _searchLastNameCtrl.text = dep.lastNameCtrl.text.trim();
      _searchFirstNameCtrl.text = dep.firstNameCtrl.text.trim();
      _searchMiddleNameCtrl.text = dep.middleNameCtrl.text.trim();
      _searchLgu = 'All LGUs';
      _searchBarangay = 'All Barangays';
      _searchResults = dep.possibleMatches;
      _searchPerformed = true;
      _isSearching = false;
      _searchFromForm = true;
      _currentStep = MemberFormStep.voterSearch;
    });
  }

  void _removeDependentRow(int index) {
    setState(() {
      final item = _dependentMembers.removeAt(index);
      _voterSearchDependentIndex = null;
      item.dispose();
    });
  }

  Future<void> _pickAvatar() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['jpg', 'jpeg', 'png'],
      withData: true,
    );
    if (result != null && result.files.first.bytes != null) {
      final rawBytes = result.files.first.bytes!;
      setState(() => _isUploadingPhoto = true);
      try {
        final compressed = await compressPhoto(rawBytes);
        setState(() {
          _avatarBytes = compressed;
          _avatarName = result.files.first.name;
        });
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: const Text('That photo could not be read. Try a different JPG or PNG.'),
            backgroundColor: TropaColors.error,
          ));
        }
      } finally {
        if (mounted) setState(() => _isUploadingPhoto = false);
      }
    }
  }

  /// What's still missing on a household member row (empty rows are ignored on save).
  List<String> _dependentProblems(DependentMemberData d) {
    final last = d.lastNameCtrl.text.trim();
    final first = d.firstNameCtrl.text.trim();
    if (last.isEmpty && first.isEmpty) return const [];
    return [
      if (last.isEmpty) 'last name',
      if (first.isEmpty) 'first name',
      if (d.sectors.contains('Student') && d.yearLevel == null) 'year level',
      if (d.birthdayInvalid || d.birthDate == null) 'birthday',
      if (d.gender == null) 'gender',
      if (_contactError(d.contactCtrl.text) != null) 'contact number',
    ];
  }

  // ---------------------------------------------------------------------------
  // PH mobile numbers: shown as 0917 123 4567, saved as 09171234567
  // ---------------------------------------------------------------------------

  /// Digits only, normalised to the 09… form (+63 9… / 639… / 9… are accepted).
  static String _phMobileDigits(String text) {
    var d = text.replaceAll(RegExp(r'\D'), '');
    if (d.startsWith('63')) d = '0${d.substring(2)}';
    if (d.startsWith('9')) d = '0$d';
    return d;
  }

  static bool _isValidPhMobile(String text) => RegExp(r'^09\d{9}$').hasMatch(_phMobileDigits(text));

  /// PhilHealth number as 15-025721285-7 (2-9-1 digits); partial input is grouped as far as it goes.
  static String _formatPhic(String raw) {
    var digits = raw.replaceAll(RegExp(r'\D'), '');
    if (digits.isEmpty) return raw.trim();
    if (digits.length > 12) digits = digits.substring(0, 12);
    final b = StringBuffer(digits.substring(0, digits.length.clamp(0, 2)));
    if (digits.length > 2) b.write('-${digits.substring(2, digits.length.clamp(2, 11))}');
    if (digits.length > 11) b.write('-${digits.substring(11)}');
    return b.toString();
  }

  static String _formatPhMobile(String digits) {
    final b = StringBuffer();
    for (var i = 0; i < digits.length; i++) {
      if (i == 4 || i == 7) b.write(' ');
      b.write(digits[i]);
    }
    return b.toString();
  }

  /// Pre-filled numbers are tidied when valid; anything else is kept as-is so the check flags it.
  static String _displayContact(String? raw) {
    final text = (raw ?? '').trim();
    return _isValidPhMobile(text) ? _formatPhMobile(_phMobileDigits(text)) : text;
  }

  /// Optional field: empty is fine, otherwise it must be an 11-digit PH mobile number.
  static String? _contactError(String? text) {
    final t = (text ?? '').trim();
    if (t.isEmpty || _isValidPhMobile(t)) return null;
    return 'Enter an 11-digit PH mobile number (09XX XXX XXXX)';
  }

  /// Sector/age mismatches worth a second look (never blocks saving).
  List<String> _sectorAgeWarnings(Set<String> sectors, DateTime? birth) {
    if (birth == null) return const [];
    final age = _ageOn(birth);
    return [
      if (sectors.contains('Youth') && (age < 15 || age > 30)) 'Youth is usually 15–30; this member is $age.',
      if (sectors.contains('Senior Citizen') && age < 60) 'Senior Citizen is usually 60+; this member is $age.',
    ];
  }

  Widget _buildSectorWarnings(List<String> warnings) {
    if (warnings.isEmpty) return const SizedBox.shrink();
    const amber = Color(0xFFB45309);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final w in warnings)
            Row(
              children: [
                const Icon(Icons.info_outline, size: 14, color: amber),
                const SizedBox(width: 6),
                Flexible(child: Text(w, style: GoogleFonts.inter(fontSize: 11.5, color: amber))),
              ],
            ),
        ],
      ),
    );
  }

  /// Set synchronously on entry, unlike [_isSaving] (set only after the checks below await), so a
  /// double click or Enter + click can't start a second save that inserts the member twice.
  bool _saveInFlight = false;

  Future<bool> _saveMemberRecord() async {
    if (_saveInFlight) return false;
    _saveInFlight = true;
    try {
      return await _saveMemberRecordOnce();
    } finally {
      _saveInFlight = false;
    }
  }

  Future<bool> _saveMemberRecordOnce() async {
    // Leave any half-typed field so its "still typing" leniency ends and it's checked;
    // the focus change applies asynchronously (it also expands 2-digit years), so wait for it
    FocusScope.of(context).unfocus();
    await Future<void>.delayed(Duration.zero);
    if (!mounted) return false;
    if (_isHouseholdLeader) {
      final incomplete = [
        for (var i = 0; i < _dependentMembers.length; i++)
          if (_dependentProblems(_dependentMembers[i]).isNotEmpty) i,
      ];
      if (incomplete.isNotEmpty) {
        setState(() {
          for (final i in incomplete) {
            _dependentMembers[i].expanded = true;
          }
        });
        _revealDependent(_dependentMembers[incomplete.first]);
        // Once the reopened cards are built, mark their empty/invalid fields in red too
        WidgetsBinding.instance.addPostFrameCallback((_) => _formKey.currentState?.validate());
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Complete household member ${incomplete.map((i) => '#${i + 1}').join(', ')}: '
              '${_dependentProblems(_dependentMembers[incomplete.first]).join(', ')}.'),
        ));
        return false;
      }
      // A household member card repeating the leader (or an earlier card) would save the person twice
      String key(String last, String first, DateTime? birth) =>
          '${last.trim().toUpperCase()}|${first.trim().toUpperCase()}|'
          '${birth == null ? '' : '${birth.year}-${birth.month}-${birth.day}'}';
      final seen = {key(_lastNameCtrl.text, _firstNameCtrl.text, _birthDate)};
      for (var i = 0; i < _dependentMembers.length; i++) {
        final d = _dependentMembers[i];
        if (d.firstNameCtrl.text.trim().isEmpty || d.lastNameCtrl.text.trim().isEmpty) continue;
        if (!seen.add(key(d.lastNameCtrl.text, d.firstNameCtrl.text, d.birthDate))) {
          setState(() => d.expanded = true);
          _revealDependent(d);
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('Household member #${i + 1} (${d.firstNameCtrl.text.trim()} ${d.lastNameCtrl.text.trim()}) '
                'is entered twice. Remove the extra card.'),
            backgroundColor: TropaColors.error,
          ));
          return false;
        }
      }
    }
    // The purok must come from the barangay's purok list (checked here too in case the list was still loading)
    final locationId = _locationId;
    if (!_locationLocked && _purok.isNotEmpty && locationId != null) {
      final puroks = await ref.read(puroksProvider(locationId).future);
      if (!mounted) return false;
      if (puroks.isNotEmpty && !puroks.any((p) => p.name == _purok)) {
        setState(() {
          _unlistedPurok = _purok;
          _purok = '';
          _purokId = null;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) => _formKey.currentState?.validate());
        return false;
      }
    }
    if (_formKey.currentState?.validate() != true) {
      setState(() {}); // refresh field decorations (e.g. red calendar icon) after the check
      return false;
    }
    if (!_createsNewHousehold && _existingHouseholdId == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('This member has no household. Tick "Household Leader" to create one, '
            'or add them from their household with "Add TROPA Member".'),
      ));
      return false;
    }

    // Same person already in this household (e.g. saved earlier from another device): don't add again
    if (widget.existing == null && !_createsNewHousehold && _existingHouseholdId != null) {
      final twin = await ref.read(supabaseServiceProvider).findMemberInHousehold(
            householdId: _existingHouseholdId!,
            lastname: _lastNameCtrl.text,
            firstname: _firstNameCtrl.text,
            birthDate: _birthDate,
          );
      if (!mounted) return false;
      if (twin != null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('${twin.fullName} is already a member of this household.'),
          backgroundColor: TropaColors.error,
        ));
        return false;
      }
    }

    // Possibly encoded already (anywhere in the barangay, e.g. by another encoder or the old system):
    // show the likely matches and let the encoder go back or save anyway.
    if (widget.existing == null && !await _confirmPossibleDuplicates()) return false;
    if (!mounted) return false;
    // On the Tropa Finder blocklist (HOLD): warn before adding them as a member.
    if (widget.existing == null && !await _confirmBlocklisted()) return false;
    if (!mounted) return false;

    setState(() => _isSaving = true);
    try {
      final service = ref.read(supabaseServiceProvider);
      final memberId = widget.existing?.id ?? const Uuid().v4();
      final purokId = _resolvedPurokId;

      // Upload first, so a failed upload (e.g. offline) stops the save before anything is written.
      var avatarUrl = widget.existing?.profilePictureUrl;
      if (_avatarBytes != null) {
        avatarUrl = await service.uploadProfilePicture(memberId: memberId, bytes: _avatarBytes!);
      }

      Household? newHousehold;
      if (_createsNewHousehold) {
        // Approximate house location: a random point near the barangay center.
        final center = barangayCenter(_locations, _lgu, _barangay);
        final point = center == null ? null : jitterAround(center);
        newHousehold = await service.createHousehold(Household(
          id: const Uuid().v4(),
          householdName: _generatedHouseholdName,
          lgu: _lgu,
          barangay: _barangay,
          purok: _purok,
          purokId: purokId,
          latitude: point?.latitude,
          longitude: point?.longitude,
          totalMembers: 1 +
              _dependentMembers
                  .where((d) => d.firstNameCtrl.text.trim().isNotEmpty && d.lastNameCtrl.text.trim().isNotEmpty)
                  .length,
          activeMembers: 1,
          status: 'active',
          createdDate: phNow(),
          updatedDate: phNow(),
          createdBy: ref.read(supabaseServiceProvider).currentAuthUser?.email ?? '',
        ));
      }

      final targetHouseholdId = newHousehold?.id ?? _existingHouseholdId!;

      final age = _birthDate != null ? _ageOn(_birthDate!) : (widget.existing?.age ?? 30);

      final primaryMember = FamilyMember(
        id: memberId,
        householdId: targetHouseholdId,
        firstname: _firstNameCtrl.text.trim(),
        lastname: _lastNameCtrl.text.trim(),
        middlename: _middleNameCtrl.text.trim().isNotEmpty ? _middleNameCtrl.text.trim() : null,
        extension: _suffix,
        contactNumber: _phMobileDigits(_contactCtrl.text).isNotEmpty ? _phMobileDigits(_contactCtrl.text) : null,
        lgu: _lgu,
        barangay: _barangay,
        purok: _purok,
        purokId: purokId,
        sector: _joinSectors(_selectedSectors),
        yearLevel: _selectedSectors.contains('Student') ? _yearLevel : null,
        gender: _gender,
        religion: _religionValue(_religion, _religionOtherCtrl),
        birthDate: _birthDate,
        membershipDate: _effectiveMembershipDate,
        age: age,
        isHouseholdLeader: _isHouseholdLeader,
        isCooperativeMember: true,
        isVoter: _isVoter,
        listingStatus: _listingStatus,
        trucareMember: _trucareMember,
        phicMember: _phicMember,
        phicNo: _phicNoCtrl.text.trim().isNotEmpty ? _phicNoCtrl.text.trim() : null,
        profilePictureUrl: avatarUrl,
        createdDate: widget.existing?.createdDate ?? phNow(),
        updatedDate: phNow(),
        createdBy: widget.existing?.createdBy ?? ref.read(supabaseServiceProvider).currentAuthUser?.email,
      );

      // The notifier swallows errors (null / false), so surface them as a failed save
      if (widget.existing == null) {
        final created = await ref.read(memberListNotifierProvider.notifier).addMember(primaryMember);
        if (created == null) throw Exception('the member could not be saved');
        _savedMember = created;
      } else {
        final ok = await ref.read(memberListNotifierProvider.notifier).updateMember(primaryMember);
        if (!ok) throw Exception('the changes could not be saved');
        _savedMember = primaryMember;
        // Now leading a household of their own: their dues receipts follow them, as on a transfer
        if (newHousehold != null) await service.moveMemberDues(memberId, newHousehold.id);
      }

      // Save additional dependent rows if entered (only when this member leads the household)
      final List<FamilyMember> dependentsToSave = [];
      for (var d in _isHouseholdLeader ? _dependentMembers : const <DependentMemberData>[]) {
        final fName = d.firstNameCtrl.text.trim();
        final lName = d.lastNameCtrl.text.trim();
        if (fName.isNotEmpty && lName.isNotEmpty) {
          final depAge = d.birthDate != null ? _ageOn(d.birthDate!) : null;
          dependentsToSave.add(FamilyMember(
            id: const Uuid().v4(),
            householdId: targetHouseholdId,
            firstname: fName,
            lastname: lName,
            middlename: d.middleNameCtrl.text.trim().isNotEmpty ? d.middleNameCtrl.text.trim() : null,
            extension: d.suffix,
            contactNumber: _phMobileDigits(d.contactCtrl.text).isNotEmpty ? _phMobileDigits(d.contactCtrl.text) : null,
            lgu: _lgu,
            barangay: _barangay,
            purok: _purok,
            purokId: purokId,
            sector: _joinSectors(d.sectors),
            yearLevel: d.sectors.contains('Student') ? d.yearLevel : null,
            gender: d.gender,
            religion: _religionValue(d.religion, d.religionOtherCtrl),
            birthDate: d.birthDate,
            membershipDate: _effectiveMembershipDate, // household members share the leader's membership date
            age: depAge,
            isHouseholdLeader: false,
            isCooperativeMember: true,
            isVoter: d.fromVoterRecord, // only when a voter record was picked for this row
            listingStatus: 'TROPA MEMBER',
            trucareMember: d.trucareMember,
            phicMember: d.phicMember,
            phicNo: d.phicMember && d.phicNoCtrl.text.trim().isNotEmpty ? d.phicNoCtrl.text.trim() : null,
            createdDate: phNow(),
            updatedDate: phNow(),
            createdBy: ref.read(supabaseServiceProvider).currentAuthUser?.email ?? '',
          ));
        }
      }

      if (dependentsToSave.isNotEmpty) {
        await ref.read(memberListNotifierProvider.notifier).addMembersBulk(dependentsToSave);
      }

      // Link the new household to its leader now that the member row exists
      if (newHousehold != null) {
        await service.updateHousehold(newHousehold.copyWith(householdLeaderId: memberId));
      }

      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error saving record: $e'), backgroundColor: TropaColors.error),
        );
      }
      return false;
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  static String? _ymd(DateTime? d) => d == null
      ? null
      : '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  static Map<String, dynamic> _personMap(String last, String first, String middle, DateTime? birth) => {
        'lastname': last.trim(),
        'firstname': first.trim(),
        'middlename': middle.trim(),
        'birth_date': _ymd(birth),
      };

  /// The people a new-member save would add, each with the existing members the encoder already said
  /// are someone else: the member first, then their filled-in household member cards.
  List<({Map<String, dynamic> person, Set<String> dismissed, DependentMemberData? dep})> _peopleToCheck() => [
        if (_lastNameCtrl.text.trim().isNotEmpty && _firstNameCtrl.text.trim().isNotEmpty)
          (
            person: _personMap(_lastNameCtrl.text, _firstNameCtrl.text, _middleNameCtrl.text, _birthDate),
            dismissed: _encodedDismissed,
            dep: null,
          ),
        for (final d in _isHouseholdLeader ? _dependentMembers : const <DependentMemberData>[])
          if (d.firstNameCtrl.text.trim().isNotEmpty && d.lastNameCtrl.text.trim().isNotEmpty)
            (
              person: _personMap(d.lastNameCtrl.text, d.firstNameCtrl.text, d.middleNameCtrl.text, d.birthDate),
              dismissed: d.encodedDismissed,
              dep: d,
            ),
      ];

  /// Runs on every build: when a name, birthday or the barangay changed, re-checks (after a pause in
  /// typing) whether anyone being added is already encoded, and shows it under their name.
  void _scheduleEncodedCheck() {
    final active = widget.existing == null &&
        _currentStep == MemberFormStep.memberForm &&
        _lgu.trim().isNotEmpty &&
        _barangay.trim().isNotEmpty;
    final people = active ? _peopleToCheck() : const <({Map<String, dynamic> person, Set<String> dismissed, DependentMemberData? dep})>[];
    final sig = [_lgu, _barangay, for (final p in people) p.person.values.join('|')].join('#');
    if (sig == _encodedSig) return;
    _encodedSig = sig;
    _encodedDebounce?.cancel();
    if (people.isEmpty) {
      if (_encodedMatches.isNotEmpty || _dependentMembers.any((d) => d.encodedMatches.isNotEmpty)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          setState(() {
            _encodedMatches = [];
            for (final d in _dependentMembers) {
              d.encodedMatches = [];
            }
          });
        });
      }
      return;
    }
    _encodedDebounce = Timer(const Duration(milliseconds: 500), () => _runEncodedCheck(sig, people));
  }

  Future<void> _runEncodedCheck(
      String sig, List<({Map<String, dynamic> person, Set<String> dismissed, DependentMemberData? dep})> people) async {
    final Map<int, List<Map<String, dynamic>>> found;
    try {
      found = await ref
          .read(supabaseServiceProvider)
          .findPossibleDuplicates(lgu: _lgu, barangay: _barangay, people: [for (final p in people) p.person]);
    } catch (_) {
      return;
    }
    if (!mounted || sig != _encodedSig) return; // typing went on meanwhile
    setState(() {
      _encodedMatches = [];
      for (final d in _dependentMembers) {
        d.encodedMatches = [];
      }
      for (final (i, p) in people.indexed) {
        final list = found[i] ?? const <Map<String, dynamic>>[];
        if (p.dep == null) {
          _encodedMatches = list;
        } else if (_dependentMembers.contains(p.dep)) {
          p.dep!.encodedMatches = list;
        }
      }
    });
  }

  /// Runs on every build: when the voters on screen change, looks up which are blocklisted.
  void _scheduleBlocklistCheck() {
    final ids = <String>{
      for (final v in _searchResults) v.id,
      if (_selectedVoter != null) _selectedVoter!.id,
      for (final d in _dependentMembers)
        if (d.voterId != null) d.voterId!,
    }.toList()
      ..sort();
    final sig = ids.join(',');
    if (sig == _blocklistSig) return;
    _blocklistSig = sig;
    ref.read(supabaseServiceProvider).blocklistEntries(ids).then((found) {
      if (mounted && sig == _blocklistSig) setState(() => _blocklist = found);
    }).catchError((_) {});
  }

  VoterFlag? _blocklistFor(String? voterId) => voterId == null ? null : _blocklist[voterId];

  /// Opens a blocklist entry; afterwards re-checks, in case an admin removed it.
  Future<void> _openBlocklistEntry(Voter voter) async {
    await showBlocklistDetailsDialog(context, voter);
    if (mounted) setState(() => _blocklistSig = '');
  }

  /// Red HOLD badge for a blocklisted search result (tap for the entry), or null.
  Widget? _holdBadge(VoterSearchResult v) {
    final flag = _blocklistFor(v.id);
    if (flag == null) return null;
    return Tooltip(
      message: 'Blocklisted: ${flag.reason ?? 'no reason given'}',
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => _openBlocklistEntry(v.asVoter(isFlagged: true, flagReason: flag.reason)),
        child: const TropaBadge('HOLD', color: TropaColors.error, icon: Icons.block),
      ),
    );
  }

  /// Everyone being added who is on the blocklist: by the voter picked for them, or else (typed by
  /// hand) by an exact last + first name match in the installed voter list.
  Future<List<({String adding, Voter voter, VoterFlag flag})>> _blocklistedPeople() async {
    final service = ref.read(supabaseServiceProvider);
    String nameOf(TextEditingController last, TextEditingController first, TextEditingController middle) => [
          '${last.text.trim().toUpperCase()},',
          first.text.trim().toUpperCase(),
          middle.text.trim().toUpperCase(),
        ].where((s) => s.isNotEmpty).join(' ');
    final people = <({String adding, String? voterId, VoterSearchResult? picked, String last, String first})>[
      (
        adding: nameOf(_lastNameCtrl, _firstNameCtrl, _middleNameCtrl),
        voterId: _selectedVoter?.id,
        picked: _selectedVoter,
        last: _lastNameCtrl.text,
        first: _firstNameCtrl.text,
      ),
      for (final d in _isHouseholdLeader ? _dependentMembers : const <DependentMemberData>[])
        if (d.lastNameCtrl.text.trim().isNotEmpty && d.firstNameCtrl.text.trim().isNotEmpty)
          (
            adding: nameOf(d.lastNameCtrl, d.firstNameCtrl, d.middleNameCtrl),
            voterId: d.voterId,
            picked: d.pickedVoter,
            last: d.lastNameCtrl.text,
            first: d.firstNameCtrl.text,
          ),
    ];
    final byId = await service.blocklistEntries([for (final p in people) if (p.voterId != null) p.voterId!]);
    final hits = <({String adding, Voter voter, VoterFlag flag})>[];
    for (final p in people) {
      final flag = p.voterId == null ? null : byId[p.voterId];
      if (flag != null) {
        hits.add((adding: p.adding, voter: p.picked!.asVoter(isFlagged: true, flagReason: flag.reason), flag: flag));
      } else if (p.voterId == null) {
        for (final m in await service.blocklistedVotersNamed(p.last, p.first)) {
          hits.add((adding: p.adding, voter: m.voter, flag: m.flag));
        }
      }
    }
    return hits;
  }

  /// Warns before adding anyone on the blocklist. Returns true to go on saving.
  Future<bool> _confirmBlocklisted() async {
    final List<({String adding, Voter voter, VoterFlag flag})> hits;
    try {
      hits = await _blocklistedPeople();
    } catch (_) {
      return true; // the check is a courtesy: never block a save because it failed
    }
    if (hits.isEmpty || !mounted) return mounted;
    final proceed = await showTropaDialog<bool>(
      context: context,
      builder: (_) => _BlocklistedWarningDialog(hits: hits),
    );
    return proceed == true;
  }

  /// Checks the member and their household member cards against everyone already encoded in the
  /// barangay. Returns true to go on saving: nothing matched (apart from records the encoder already
  /// marked "Not the same person"), or the encoder chose "Save anyway".
  Future<bool> _confirmPossibleDuplicates() async {
    final checked = _peopleToCheck();
    final people = [for (final p in checked) p.person];
    final Map<int, List<Map<String, dynamic>>> matches;
    try {
      final found = await ref
          .read(supabaseServiceProvider)
          .findPossibleDuplicates(lgu: _lgu, barangay: _barangay, people: people);
      matches = {
        for (final e in found.entries)
          if (e.value.where((m) => !checked[e.key].dismissed.contains(m['id'])).toList() case final left
              when left.isNotEmpty)
            e.key: left,
      };
    } catch (_) {
      return true; // the check is a courtesy: never block a save because it failed
    }
    if (matches.isEmpty || !mounted) return mounted;
    final proceed = await showTropaDialog<bool>(
      context: context,
      builder: (_) => _PossibleDuplicatesDialog(people: people, matches: matches),
    );
    return proceed == true;
  }

  /// "Save TROPA Member" / "Update Profile" button and Ctrl/Cmd+S.
  Future<void> _saveAndClose() async {
    if (_isSaving || _currentStep != MemberFormStep.memberForm) return;
    final nav = Navigator.of(context);
    final success = await _saveMemberRecord();
    if (success && mounted) {
      nav.pop(_savedMember);
    }
  }

  /// "Save & Add Another" button and Ctrl/Cmd+Shift+S (new members only).
  Future<void> _saveAndAddAnother() async {
    if (_isSaving || widget.existing != null || _currentStep != MemberFormStep.memberForm) return;
    final success = await _saveMemberRecord();
    if (success && mounted) {
      _resetFormForAnother();
    }
  }

  void _resetFormForAnother() {
    setState(() {
      _searchFromForm = false;
      _currentStep = MemberFormStep.voterSearch;
      _selectedVoter = null;
      _searchResults = [];
      _searchPerformed = false;
      _searchLastNameCtrl.clear();
      _searchFirstNameCtrl.clear();
      _searchMiddleNameCtrl.clear();
      _searchLgu = 'All LGUs';
      _searchBarangay = 'All Barangays';

      _lastNameCtrl.clear();
      _firstNameCtrl.clear();
      _middleNameCtrl.clear();
      _suffix = null;
      _contactCtrl.clear();
      _phicNoCtrl.clear();
      _birthDate = null;
      _membershipDate = phToday();
      _selectedSectors.clear();
      _selectedSectors.add('General');
      _seniorAutoChecked = false;
      _yearLevel = null;
      _gender = null;
      _religion = null;
      _religionOtherCtrl.clear();
      _trucareMember = false;
      _phicMember = false;
      _isHouseholdLeader = false;
      _selectedHousehold = widget.presetHousehold;
      _voterSearchDependentIndex = null;
      _possibleMatches = [];
      _encodedMatches = [];
      _encodedDismissed.clear();
      _isVoter = false;
      _listingStatus = 'TROPA MEMBER';
      _avatarBytes = null;
      _avatarName = null;

      for (var d in _dependentMembers) {
        d.dispose();
      }
      _dependentMembers.clear();
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'TROPA Member saved! Returning to voter search for next entry.',
          style: TextStyle(color: TropaColors.onPrimaryOf(context)),
        ),
        backgroundColor: TropaColors.primaryOf(context),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(locationsProvider);
    ref.watch(barangayStartMonthsProvider);
    _scheduleEncodedCheck();
    _scheduleBlocklistCheck();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final dlgBg = TropaColors.cardOf(context);
    final textCol = TropaColors.textHigh(context);
    final subtextCol = TropaColors.textMedium(context);
    final borderCol = TropaColors.borderOf(context);
    final cardBg = TropaColors.subtleOf(context);
    final inputFill = TropaColors.subtleOf(context);
    final primaryCol = TropaColors.primaryOf(context);
    final onPrimaryCol = TropaColors.onPrimaryOf(context);

    final screenWidth = MediaQuery.of(context).size.width;
    // Phones get the whole screen; elsewhere the intake form grows on big screens and the
    // summary sidebar only appears when there's room for it
    final compact = TropaBreakpoints.isCompact(screenWidth);
    final dialogWidth = compact
        ? screenWidth
        : _currentStep != MemberFormStep.memberForm
            ? (screenWidth * 0.92).clamp(740.0, 900.0)
            : (screenWidth * 0.94).clamp(740.0, 1380.0);
    _sidebarVisible = _currentStep == MemberFormStep.memberForm && dialogWidth >= 1080;

    // Esc and the barrier also step back out of the search rather than discarding the form
    return PopScope(
      canPop: !_closesSearchOnly,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _closeSearchToForm();
      },
      child: Dialog(
      backgroundColor: dlgBg,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(compact ? 0 : 16)),
      insetPadding: compact ? EdgeInsets.zero : const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: dialogWidth,
          maxHeight: MediaQuery.of(context).size.height * (compact ? 1 : 0.92),
        ),
        child: SafeArea(
          top: compact,
          bottom: compact,
          left: compact,
          right: compact,
          child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Modal Top Header
            Container(
              padding: _currentStep != MemberFormStep.memberForm
                  ? const EdgeInsets.fromLTRB(20, 18, 12, 18)
                  : const EdgeInsets.fromLTRB(28, 20, 20, 16),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: borderCol)),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          widget.existing == null ? 'Add New TROPA Member' : 'Edit TROPA Member Profile',
                          overflow: TextOverflow.ellipsis,
                          style: GoogleFonts.manrope(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                            color: textCol,
                          ),
                        ),
                      ),
                      if (!compact && widget.existing == null && _currentStep == MemberFormStep.memberForm) ...[
                        const SizedBox(width: 12),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: primaryCol.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            'Step 2: Intake Details',
                            style: GoogleFonts.inter(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: primaryCol,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  ),
                  IconButton(
                    icon: Icon(Icons.close, color: subtextCol, size: 22),
                    tooltip: _closesSearchOnly ? 'Back to the form' : 'Close',
                    onPressed: () => _closesSearchOnly ? _closeSearchToForm() : Navigator.of(context).pop(_savedMember),
                  ),
                ],
              ),
            ),

            // Content changes based on Step
            // Search step hugs its content; intake form fills the available height
            if (_currentStep == MemberFormStep.encodingSet)
              Flexible(
                child: _buildStep0EncodingSet(borderCol, textCol, subtextCol, primaryCol, onPrimaryCol),
              )
            else if (_currentStep == MemberFormStep.voterSearch)
              Flexible(
                child: _buildStep1VoterSearch(
                    isDark, cardBg, borderCol, textCol, subtextCol, inputFill, primaryCol, onPrimaryCol),
              )
            else
              Expanded(
                child: _buildStep2MemberForm(
                    isDark, cardBg, borderCol, textCol, subtextCol, inputFill, primaryCol, onPrimaryCol),
              ),
          ],
        ),
        ),
      ),
      ),
    );
  }

  /// Dialog keyboard shortcuts (Ctrl or Cmd). Registered on [HardwareKeyboard] rather than as
  /// widget shortcuts so they work even when nothing in the form has focus, e.g. right after
  /// ticking a checkbox or picking a voter.
  bool _onDialogKey(KeyEvent event) {
    if (event is! KeyDownEvent || !mounted || ModalRoute.of(context)?.isCurrent != true) return false;
    final keys = HardwareKeyboard.instance;
    if (!keys.isControlPressed && !keys.isMetaPressed) return false;
    final shift = keys.isShiftPressed;
    final key = event.logicalKey;
    final VoidCallback? action = switch (_currentStep) {
      MemberFormStep.voterSearch when shift && key == LogicalKeyboardKey.keyN => _skipToManualForm,
      MemberFormStep.memberForm when shift && key == LogicalKeyboardKey.keyA => _addDependentRowFromShortcut,
      MemberFormStep.memberForm when shift && key == LogicalKeyboardKey.keyS => _saveAndAddAnother,
      MemberFormStep.memberForm when !shift && key == LogicalKeyboardKey.keyS => _saveAndClose,
      MemberFormStep.memberForm when shift && key == LogicalKeyboardKey.keyM => _reviewMatchesFromShortcut,
      _ => null,
    };
    action?.call();
    return action != null;
  }

  /// Focuses a field that is only built on the next frame (e.g. the PHIC No. box after ticking PhilHealth).
  void _focusNextFrame(FocusNode node) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && node.context != null) node.requestFocus();
    });
  }

  bool get _closesSearchOnly => _currentStep == MemberFormStep.voterSearch && _searchFromForm;

  // =========================================================================
  // STEP 1: Find Voter Record Screen (Screenshot 2)
  // =========================================================================
  Widget _buildStep1VoterSearch(
    bool isDark,
    Color cardBg,
    Color borderCol,
    Color textCol,
    Color subtextCol,
    Color inputFill,
    Color primaryCol,
    Color onPrimaryCol,
  ) {
    final fieldText = GoogleFonts.inter(fontSize: 13, color: textCol);
    final fieldFill = TropaColors.fieldFillOf(context);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.search, color: primaryCol, size: 18),
              const SizedBox(width: 10),
              Text(
                _voterSearchDependentIndex != null
                    ? 'Find Voter Record — Household Member #${_voterSearchDependentIndex! + 1}'
                    : 'Find Voter Record',
                style: GoogleFonts.inter(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: textCol,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            _voterSearchDependentIndex != null
                ? 'Select a voter to fill this household member, or go back to the form.'
                : 'Filter by location and search by name, or skip to fill the form manually.',
            style: GoogleFonts.inter(fontSize: 11.5, color: subtextCol),
          ),
          if (_locationSet && _voterSearchDependentIndex == null) ...[
            const SizedBox(height: 14),
            _buildEncodingSetBanner(borderCol, textCol, subtextCol, primaryCol),
          ],
          const SizedBox(height: 22),

          // Row 1: LGU and Barangay Filters
          ResponsiveFieldRow(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _labeledField(
                  'LGU',
                  subtextCol,
                  DropdownButtonFormField<String>(
                    value:
                        _withCurrent(['All LGUs', ..._lgus], _searchLgu).contains(_searchLgu) ? _searchLgu : 'All LGUs',
                    isExpanded: true,
                    icon: TropaStyles.dropdownIcon(context),
                    decoration: _searchBoxDecoration(null, borderCol, fieldFill, primaryCol, subtextCol),
                    dropdownColor: TropaColors.cardOf(context),
                    style: fieldText,
                    items: _withCurrent(['All LGUs', ..._lgus], _searchLgu)
                        .map((l) => DropdownMenuItem(
                            value: l, child: Text(l, style: fieldText, overflow: TextOverflow.ellipsis)))
                        .toList(),
                    onChanged: (v) {
                      if (v != null) {
                        setState(() {
                          _searchLgu = v;
                          // Barangay list depends on the LGU
                          if (!_barangaysFor(v).contains(_searchBarangay)) _searchBarangay = 'All Barangays';
                        });
                        _executeVoterSearch();
                      }
                    },
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _labeledField(
                  'Barangay',
                  subtextCol,
                  DropdownButtonFormField<String>(
                    value: _withCurrent(['All Barangays', ..._barangaysFor(_searchLgu)], _searchBarangay)
                            .contains(_searchBarangay)
                        ? _searchBarangay
                        : 'All Barangays',
                    isExpanded: true,
                    icon: TropaStyles.dropdownIcon(context),
                    decoration: _searchBoxDecoration(null, borderCol, fieldFill, primaryCol, subtextCol),
                    dropdownColor: TropaColors.cardOf(context),
                    style: fieldText,
                    items: _withCurrent(['All Barangays', ..._barangaysFor(_searchLgu)], _searchBarangay)
                        .map((b) => DropdownMenuItem(
                            value: b, child: Text(b, style: fieldText, overflow: TextOverflow.ellipsis)))
                        .toList(),
                    onChanged: (v) {
                      if (v != null) {
                        setState(() => _searchBarangay = v);
                        _executeVoterSearch();
                      }
                    },
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),

          // Row 2: Last Name, First Name, Middle Name
          Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: _onSearchFieldKey,
            child: ResponsiveFieldRow(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _labeledField(
                  'Last Name',
                  subtextCol,
                  TextField(
                    inputFormatters: const [UpperCaseFormatter()],
                    textCapitalization: TextCapitalization.characters,
                    controller: _searchLastNameCtrl,
                    autofocus: true,
                    style: fieldText,
                    decoration: _searchBoxDecoration(
                        'Search last name...', borderCol, fieldFill, primaryCol, subtextCol,
                        withIcon: true),
                    onChanged: (_) => _onSearchFieldChanged(),
                    // Enter picks the highlighted result; replacing the default also keeps focus here.
                    onEditingComplete: _selectHighlightedResult,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _labeledField(
                  'First Name',
                  subtextCol,
                  TextField(
                    inputFormatters: const [UpperCaseFormatter()],
                    textCapitalization: TextCapitalization.characters,
                    controller: _searchFirstNameCtrl,
                    style: fieldText,
                    decoration: _searchBoxDecoration(
                        'Search first name...', borderCol, fieldFill, primaryCol, subtextCol,
                        withIcon: true),
                    onChanged: (_) => _onSearchFieldChanged(),
                    // Enter picks the highlighted result; replacing the default also keeps focus here.
                    onEditingComplete: _selectHighlightedResult,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _labeledField(
                  'Middle Name',
                  subtextCol,
                  TextField(
                    inputFormatters: const [UpperCaseFormatter()],
                    textCapitalization: TextCapitalization.characters,
                    controller: _searchMiddleNameCtrl,
                    style: fieldText,
                    decoration: _searchBoxDecoration(
                        'Search middle name...', borderCol, fieldFill, primaryCol, subtextCol,
                        withIcon: true),
                    onChanged: (_) => _onSearchFieldChanged(),
                    // Enter picks the highlighted result; replacing the default also keeps focus here.
                    onEditingComplete: _selectHighlightedResult,
                  ),
                ),
              ),
            ],
          ),
          ),

          if (_isSearching) ...[
            const SizedBox(height: 14),
            LinearProgressIndicator(color: primaryCol, minHeight: 2),
          ],

          // Results Table — only shown once a search has been made
          if (_searchPerformed && !_isSearching || _searchResults.isNotEmpty) ...[
            const SizedBox(height: 16),
            Container(
              decoration: BoxDecoration(
                color: TropaColors.cardOf(context),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: borderCol),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Column(
                  children: [
                    // Table Header (phones show each result as a card instead)
                    if (!context.isCompactScreen)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                        color: TropaColors.chipOf(context),
                        border: Border(bottom: BorderSide(color: borderCol)),
                      ),
                      child: Row(
                        children: [
                          Expanded(flex: 4, child: _tableHeader('LAST NAME', subtextCol)),
                          Expanded(flex: 6, child: _tableHeader('FIRST NAME', subtextCol)),
                          Expanded(flex: 4, child: _tableHeader('MIDDLE NAME', subtextCol)),
                          Expanded(flex: 4, child: _tableHeader('LGU', subtextCol)),
                          Expanded(flex: 4, child: _tableHeader('BRGY', subtextCol)),
                          Expanded(flex: 4, child: _tableHeader('STATUS', subtextCol)),
                          Expanded(flex: 3, child: Center(child: _tableHeader('ACTION', subtextCol))),
                        ],
                      ),
                    ),

                    // Table Body
                    if (_searchResults.isNotEmpty)
                      ListView.separated(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        itemCount: _searchResults.length,
                        separatorBuilder: (_, __) => Divider(height: 1, color: borderCol),
                        itemBuilder: (context, idx) {
                          final v = _searchResults[idx];
                          final cell = GoogleFonts.inter(fontSize: 12, color: textCol);
                          final mutedCell = GoogleFonts.inter(fontSize: 12, color: subtextCol);
                          if (context.isCompactScreen) {
                            return _searchResultRow(idx, primaryCol, Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(v.fullName,
                                            style: cell.copyWith(fontWeight: FontWeight.w700)),
                                        const SizedBox(height: 2),
                                        Text('${v.barangay}, ${v.lgu} · ${v.status.toUpperCase()}', style: mutedCell),
                                        if (_holdBadge(v) case final hold?) ...[
                                          const SizedBox(height: 4),
                                          hold,
                                        ],
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  _voterSelectButton(v, primaryCol),
                                ],
                              ),
                            ));
                          }
                          return _searchResultRow(idx, primaryCol, Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                            child: Row(
                              children: [
                                Expanded(
                                  flex: 4,
                                  child: Text(v.lastName, style: cell.copyWith(fontWeight: FontWeight.w700)),
                                ),
                                Expanded(flex: 6, child: Text(v.firstNameWithSuffix, style: cell)),
                                Expanded(flex: 4, child: Text(v.middleName ?? '-', style: cell)),
                                Expanded(flex: 4, child: Text(v.lgu, style: mutedCell)),
                                Expanded(flex: 4, child: Text(v.barangay, style: mutedCell)),
                                Expanded(
                                  flex: 4,
                                  child: Align(
                                    alignment: Alignment.centerLeft,
                                    child: Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      crossAxisAlignment: WrapCrossAlignment.center,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                                          decoration: BoxDecoration(
                                            color: TropaColors.chipOf(context),
                                            borderRadius: BorderRadius.circular(4),
                                          ),
                                          child: Text(
                                            v.status.toUpperCase(),
                                            style: GoogleFonts.inter(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              letterSpacing: 0.3,
                                              color: textCol,
                                            ),
                                          ),
                                        ),
                                        if (_holdBadge(v) case final hold?) hold,
                                      ],
                                    ),
                                  ),
                                ),
                                Expanded(
                                  flex: 3,
                                  child: Center(child: _voterSelectButton(v, primaryCol)),
                                ),
                              ],
                            ),
                          ));
                        },
                      )
                    else
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 20),
                        child: Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.person_search_outlined, size: 32, color: subtextCol),
                              const SizedBox(height: 8),
                              Text(
                                'No registered voter records found.',
                                style: GoogleFonts.inter(fontSize: 12, color: subtextCol),
                                textAlign: TextAlign.center,
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],

          const SizedBox(height: 18),

          // Bottom Skip Link
          Align(
            alignment: Alignment.centerRight,
            child: Tooltip(
              message: 'Ctrl+Shift+N (⌘⇧N on Mac)',
              child: InkWell(
              onTap: _skipToManualForm,
              borderRadius: BorderRadius.circular(4),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(
                  _voterSearchDependentIndex != null ? 'Back to the form' : 'Skip — fill the form manually',
                  style: GoogleFonts.inter(
                    fontSize: 12,
                    decoration: TextDecoration.underline,
                    decorationColor: subtextCol,
                    color: subtextCol,
                  ),
                ),
              ),
            ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _underlinedLink(String text, Color color, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(4),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Text(
          text,
          style: GoogleFonts.inter(
            fontSize: 12,
            decoration: TextDecoration.underline,
            decorationColor: color,
            color: color,
          ),
        ),
      ),
    );
  }

  // =========================================================================
  // STEP 0: Encoding Set (LGU / barangay / purok shared by every member added in this dialog)
  // =========================================================================
  Widget _buildStep0EncodingSet(Color borderCol, Color textCol, Color subtextCol, Color primaryCol, Color onPrimaryCol) {
    final fieldText = GoogleFonts.inter(fontSize: 13, color: textCol);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
      child: Form(
        key: _setFormKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(Icons.place_outlined, color: primaryCol, size: 18),
                const SizedBox(width: 10),
                Text(
                  'Encoding Set',
                  style: GoogleFonts.inter(fontSize: 14, fontWeight: FontWeight.w700, color: textCol),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              "Pick the purok you're encoding; every member added here is saved under it.",
              style: GoogleFonts.inter(fontSize: 11.5, color: subtextCol),
            ),
            const SizedBox(height: 22),
            ResponsiveFieldRow(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _labeledField(
                    'LGU *',
                    subtextCol,
                    DropdownButtonFormField<String>(
                      value: _lgu.isEmpty ? null : _lgu,
                      isExpanded: true,
                      icon: TropaStyles.dropdownIcon(context),
                      decoration: _searchBoxDecoration(null, borderCol, _fieldFill, primaryCol, subtextCol),
                      dropdownColor: TropaColors.cardOf(context),
                      style: fieldText,
                      hint: Text('Select LGU', style: fieldText),
                      items: _withCurrent(_lgus, _lgu)
                          .map((l) => DropdownMenuItem(
                              value: l, child: Text(l, style: fieldText, overflow: TextOverflow.ellipsis)))
                          .toList(),
                      validator: (v) => (v == null || v.isEmpty) ? 'Required' : null,
                      onChanged: (v) {
                        if (v == null || v == _lgu) return;
                        setState(() {
                          _lgu = v;
                          // Barangay list depends on the LGU
                          if (!_barangaysFor(v).contains(_barangay)) _barangay = '';
                          _purok = '';
                          _unlistedPurok = null;
                          _purokId = null;
                        });
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _labeledField(
                    'Barangay *',
                    subtextCol,
                    DropdownButtonFormField<String>(
                      // Keyed by LGU so the field resets cleanly when the LGU changes
                      key: ValueKey('set-barangay-$_lgu'),
                      value: _barangay.isEmpty ? null : _barangay,
                      isExpanded: true,
                      icon: TropaStyles.dropdownIcon(context),
                      decoration: _searchBoxDecoration(null, borderCol, _fieldFill, primaryCol, subtextCol),
                      dropdownColor: TropaColors.cardOf(context),
                      style: fieldText,
                      hint: Text(_lgu.isEmpty ? 'Select LGU First' : 'Select Barangay', style: fieldText),
                      items: _lgu.isEmpty
                          ? const []
                          : _withCurrent(_barangaysFor(_lgu), _barangay)
                              .map((b) => DropdownMenuItem(
                                  value: b, child: Text(b, style: fieldText, overflow: TextOverflow.ellipsis)))
                              .toList(),
                      validator: (v) => (v == null || v.isEmpty) ? 'Required' : null,
                      onChanged: (v) {
                        if (v == null || v == _barangay) return;
                        setState(() {
                          _barangay = v;
                          _purok = '';
                          _unlistedPurok = null;
                          _purokId = null;
                        });
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _labeledField(
                      'Purok *',
                      subtextCol,
                      _buildPurokDropdown(Theme.of(context).brightness == Brightness.dark, borderCol, textCol,
                          primaryCol, subtextCol)),
                ),
              ],
            ),
            const SizedBox(height: 24),
            Align(
              alignment: Alignment.centerRight,
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: primaryCol,
                  foregroundColor: onPrimaryCol,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                icon: const Icon(Icons.arrow_forward, size: 18),
                label: Text('Start Encoding', style: GoogleFonts.inter(fontSize: 13, fontWeight: FontWeight.w700)),
                onPressed: _confirmEncodingSet,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Encoding-set banner on the voter search: where the next member will be saved.
  Widget _buildEncodingSetBanner(Color borderCol, Color textCol, Color subtextCol, Color primaryCol) {
    final where = [if (_purok.isNotEmpty) _purok, _barangay, _lgu].join(' · ');
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: primaryCol.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: primaryCol.withValues(alpha: 0.3)),
      ),
      child: Row(
        children: [
          Icon(Icons.place_outlined, size: 16, color: primaryCol),
          const SizedBox(width: 8),
          Text('Encoding: ', style: GoogleFonts.inter(fontSize: 12, color: subtextCol)),
          Expanded(
            child: Text(where,
                overflow: TextOverflow.ellipsis,
                style: GoogleFonts.inter(fontSize: 12, fontWeight: FontWeight.w700, color: textCol)),
          ),
          const SizedBox(width: 8),
          _underlinedLink('Change', subtextCol, _changeEncodingSet),
        ],
      ),
    );
  }

  Widget _labeledField(String label, Color subtextCol, Widget field) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: GoogleFonts.inter(fontSize: 11.5, fontWeight: FontWeight.w500, color: subtextCol),
        ),
        const SizedBox(height: 6),
        field,
      ],
    );
  }

  InputDecoration _searchBoxDecoration(String? hint, Color borderCol, Color fillCol, Color primaryCol, Color subtextCol,
      {bool withIcon = false}) {
    return InputDecoration(
      hintText: hint,
      hintStyle: GoogleFonts.inter(fontSize: 13, color: subtextCol.withValues(alpha: 0.75)),
      prefixIcon: withIcon ? Icon(Icons.search, size: 18, color: subtextCol) : null,
      prefixIconConstraints: const BoxConstraints(minWidth: 40, minHeight: 20),
      isDense: true,
      filled: true,
      fillColor: fillCol,
      contentPadding: EdgeInsets.fromLTRB(withIcon ? 0 : 14, 13, 12, 13),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: borderCol),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: borderCol),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: primaryCol, width: 1.5),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: TropaColors.errorOf(context), width: 1.5),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: TropaColors.errorOf(context), width: 2),
      ),
      errorStyle: GoogleFonts.inter(fontSize: 11, color: TropaColors.errorOf(context)),
    );
  }

  // =========================================================================
  // STEP 2: Intake Form Screen (Screenshots 3 & 4)
  // =========================================================================
  Widget _buildStep2MemberForm(
    bool isDark,
    Color cardBg,
    Color borderCol,
    Color textCol,
    Color subtextCol,
    Color inputFill,
    Color primaryCol,
    Color onPrimaryCol,
  ) {
    return Column(
      children: [
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: SingleChildScrollView(
                  // Remembers the scroll offset while the form is swapped out for the voter search
                  key: const PageStorageKey('member-intake-form'),
                  padding: const EdgeInsets.fromLTRB(28, 14, 28, 20),
                  child: Form(
                    key: _formKey,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Back button or Voter Found Banner
                        if (_selectedVoter != null) ...[
                          _buildVoterFoundBanner(isDark, borderCol, textCol, subtextCol, primaryCol),
                          const SizedBox(height: 28),
                        ] else if (_possibleMatches.isNotEmpty) ...[
                          _buildPossibleMatchBanner(
                            isDark,
                            matches: _possibleMatches,
                            nameCtrls: [_firstNameCtrl, _middleNameCtrl, _lastNameCtrl],
                            onReview: _reviewPossibleMatches,
                            onDismiss: () => setState(() => _possibleMatches = []),
                          ),
                          const SizedBox(height: 28),
                        ] else if (widget.existing == null) ...[
                          InkWell(
                            onTap: _backToSearch,
                            borderRadius: BorderRadius.circular(6),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.arrow_back, size: 16, color: primaryCol),
                                  const SizedBox(width: 6),
                                  Text(
                                    'Back to Voter Search',
                                    style: GoogleFonts.inter(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: primaryCol,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 16),
                        ],

                        // Section 1: Personal Information (photo beside the fields)
                        _buildSectionHeader('Personal Information', textCol),
                        const SizedBox(height: 18),
                        ResponsiveFieldRow(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildPhotoPicker(isDark, borderCol, textCol, subtextCol, primaryCol),
                            const SizedBox(width: 20),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  // Row 1: Last Name, First Name, Middle Name
                                  ResponsiveFieldRow(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Expanded(
                                        child: _buildTextField(
                                          controller: _lastNameCtrl,
                                          focusNode: _lastNameFocus,
                                          label: 'Last Name *',
                                          validator: (v) => (v == null || v.trim().isEmpty) ? 'Required' : null,
                                          textCol: textCol,
                                          borderCol: borderCol,
                                          fillCol: inputFill,
                                          primaryCol: primaryCol,
                                        ),
                                      ),
                                      const SizedBox(width: 14),
                                      Expanded(
                                        child: _buildTextField(
                                          controller: _firstNameCtrl,
                                          label: 'First Name *',
                                          validator: (v) => (v == null || v.trim().isEmpty) ? 'Required' : null,
                                          textCol: textCol,
                                          borderCol: borderCol,
                                          fillCol: inputFill,
                                          primaryCol: primaryCol,
                                        ),
                                      ),
                                      const SizedBox(width: 14),
                                      Expanded(
                                        child: _buildTextField(
                                          controller: _middleNameCtrl,
                                          label: 'Middle Name',
                                          textCol: textCol,
                                          borderCol: borderCol,
                                          fillCol: inputFill,
                                          primaryCol: primaryCol,
                                        ),
                                      ),
                                      const SizedBox(width: 14),
                                      SizedBox(
                                        width: 110,
                                        child: _buildSuffixDropdown(
                                          value: _suffix,
                                          onChanged: (v) => setState(() => _suffix = v),
                                          textCol: textCol,
                                          borderCol: borderCol,
                                          primaryCol: primaryCol,
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (_visibleEncoded(_encodedMatches, _encodedDismissed) case final shown
                                      when shown.isNotEmpty) ...[
                                    const SizedBox(height: 12),
                                    _EncodedMatchesBanner(
                                      matches: shown,
                                      onNotSame: (id) => setState(() => _encodedDismissed.add(id)),
                                    ),
                                  ],
                                  const SizedBox(height: 14),

                                  // Row 2: Birthday, Contact Number (membership month is set later in Dues)
                                  ResponsiveFieldRow(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Expanded(
                                        child: _buildDatePickerField(
                                          label: 'Birthday *',
                                          date: _birthDate,
                                          hint: 'mm/dd/yyyy',
                                          isBirthDate: true,
                                          focusNode: _birthDateFocus,
                                          onDateSelected: (d) => setState(() {
                                            _birthDate = d;
                                            _applySeniorRule();
                                          }),
                                          onCleared: () => setState(() => _birthDate = null),
                                          textCol: textCol,
                                          borderCol: borderCol,
                                          fillCol: inputFill,
                                          primaryCol: primaryCol,
                                        ),
                                      ),
                                      const SizedBox(width: 14),
                                      Expanded(
                                        child: _buildTextField(
                                          controller: _contactCtrl,
                                          label: 'Contact Number',
                                          upperCase: false,
                                          hint: '0917 123 4567',
                                          inputFormatters: [_PhMobileFormatter()],
                                          keyboardType: TextInputType.phone,
                                          validator: _contactError,
                                          textCol: textCol,
                                          borderCol: borderCol,
                                          fillCol: inputFill,
                                          primaryCol: primaryCol,
                                        ),
                                      ),
                                      const SizedBox(width: 14),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            _buildReligionField(
                                              value: _religion,
                                              otherCtrl: _religionOtherCtrl,
                                              onChanged: (v) => setState(() => _religion = v),
                                              textCol: textCol,
                                              borderCol: borderCol,
                                              fillCol: inputFill,
                                              primaryCol: primaryCol,
                                              subtextCol: subtextCol,
                                            ),
                                            if (_religion != null && _dependentMembers.isNotEmpty)
                                              TextButton.icon(
                                                style: TextButton.styleFrom(
                                                    padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
                                                onPressed: _applyReligionToAll,
                                                icon: const Icon(Icons.groups_outlined, size: 16),
                                                label: Text('Use for all household members',
                                                    style: TropaText.action()),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 16),

                                  // Gender (required) with PhilHealth / TRU Care beside it
                                  Wrap(
                                    spacing: 48,
                                    runSpacing: 12,
                                    children: [
                                      _buildGenderField(
                                        key: const ValueKey('gender-main'),
                                        value: _gender,
                                        onChanged: (g) => setState(() => _gender = g),
                                        textCol: textCol,
                                        borderCol: borderCol,
                                        primaryCol: primaryCol,
                                        subtextCol: subtextCol,
                                      ),
                                      _labeledField(
                                        'Affiliations',
                                        subtextCol,
                                        Padding(
                                          padding: const EdgeInsets.only(top: 10),
                                          child: Wrap(
                                            spacing: 24,
                                            runSpacing: 10,
                                            children: [
                                              _buildCheckbox(
                                                label: 'PhilHealth Member',
                                                value: _phicMember,
                                                onChanged: (v) {
                                                  setState(() => _phicMember = v ?? false);
                                                  if (_phicMember) _focusNextFrame(_phicNoFocus);
                                                },
                                                textCol: textCol,
                                                primaryCol: primaryCol,
                                                onPrimaryCol: onPrimaryCol,
                                              ),
                                              _buildCheckbox(
                                                label: 'TRU Care Member',
                                                value: _trucareMember,
                                                onChanged: (v) => setState(() => _trucareMember = v ?? false),
                                                textCol: textCol,
                                                primaryCol: primaryCol,
                                                onPrimaryCol: onPrimaryCol,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (_phicMember) ...[
                                    const SizedBox(height: 12),
                                    ResponsiveFieldRow(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Expanded(
                                          child: _buildTextField(
                                            controller: _phicNoCtrl,
                                            focusNode: _phicNoFocus,
                                            label: 'PhilHealth (PHIC) No.',
                                            upperCase: false,
                                            hint: '00-000000000-0',
                                            keyboardType: TextInputType.number,
                                            inputFormatters: [_PhicFormatter()],
                                            textCol: textCol,
                                            borderCol: borderCol,
                                            fillCol: inputFill,
                                            primaryCol: primaryCol,
                                          ),
                                        ),
                                        const SizedBox(width: 14),
                                        const Expanded(flex: 2, child: SizedBox.shrink()),
                                      ],
                                    ),
                                  ],
                                  const SizedBox(height: 16),

                                  // Row 3: Sector chips
                                  Text('Sector *',
                                      style: GoogleFonts.inter(
                                          fontSize: 11.5, fontWeight: FontWeight.w500, color: subtextCol)),
                                  const SizedBox(height: 8),
                                  _buildSectorChips(
                                    selected: _selectedSectors,
                                    onToggle: (sector, selected) => _setSector(sector, selected),
                                    textCol: textCol,
                                    borderCol: borderCol,
                                    primaryCol: primaryCol,
                                  ),
                                  _buildSectorWarnings(_sectorAgeWarnings(_selectedSectors, _birthDate)),
                                  const SizedBox(height: 14),

                                  // Year Level (students only), in a third-width column like the fields above
                                  if (_selectedSectors.contains('Student')) ...[
                                    ResponsiveFieldRow(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Expanded(
                                          child: _buildYearLevelField(
                                            value: _yearLevel,
                                            onChanged: (v) => setState(() => _yearLevel = v),
                                            isDark: isDark,
                                            textCol: textCol,
                                            borderCol: borderCol,
                                            primaryCol: primaryCol,
                                            subtextCol: subtextCol,
                                          ),
                                        ),
                                        const SizedBox(width: 14),
                                        const Expanded(flex: 2, child: SizedBox.shrink()),
                                      ],
                                    ),
                                    const SizedBox(height: 14),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 32),

                        // Section 2: Household & Location (leader choice first: it decides the household)
                        _buildSectionHeader('Household & Location', textCol),
                        const SizedBox(height: 14),
                        if (_joiningHousehold)
                          // Joining an existing household: shown but can't be ticked
                          Row(
                            children: [
                              Icon(Icons.check_box_outline_blank, size: 22, color: subtextCol.withValues(alpha: 0.45)),
                              const SizedBox(width: 10),
                              Text('Household Leader',
                                  style: GoogleFonts.inter(fontSize: 13, color: subtextCol.withValues(alpha: 0.7))),
                            ],
                          )
                        else
                          _buildCheckbox(
                            label: 'Household Leader',
                            value: _isHouseholdLeader,
                            onChanged: (v) => setState(() => _isHouseholdLeader = v ?? false),
                            textCol: textCol,
                            primaryCol: primaryCol,
                            onPrimaryCol: onPrimaryCol,
                          ),
                        Padding(
                          padding: const EdgeInsets.only(left: 32, top: 2),
                          child: Text(
                            _joiningHousehold
                                ? 'Adding to ${widget.presetHousehold!.householdName}; this member joins as a household member.'
                                : _createsNewHousehold
                                    ? 'A new household is created for this member, and you can add the rest of the household below.'
                                    : _isHouseholdLeader
                                        ? 'This member leads their household.'
                                        : 'Tick if this member heads their household.',
                            style: GoogleFonts.inter(fontSize: 11.5, color: subtextCol),
                          ),
                        ),
                        const SizedBox(height: 16),
                        // Row 1: Household search dropdown & LGU
                        ResponsiveFieldRow(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: _labeledField(
                                'Household',
                                subtextCol,
                                _buildHouseholdNameBox(isDark, borderCol, textCol, subtextCol),
                              ),
                            ),
                            const SizedBox(width: 28),
                            Expanded(
                              child: _labeledField(
                                  'LGU *',
                                  subtextCol,
                                  DropdownButtonFormField<String>(
                                    value: _lgu.isEmpty ? null : _lgu,
                                    isExpanded: true,
                                    icon: TropaStyles.dropdownIcon(context),
                                    decoration:
                                        _searchBoxDecoration(null, borderCol, _fieldFill, primaryCol, subtextCol),
                                    dropdownColor: TropaColors.cardOf(context),
                                    hint: Text('Select LGU', style: GoogleFonts.inter(fontSize: 13, color: textCol)),
                                    disabledHint: _lockedValue(_lgu, textCol),
                                    items: _withCurrent(_lgus, _lgu).map((l) {
                                      return DropdownMenuItem(
                                        value: l,
                                        child: Text(l,
                                            overflow: TextOverflow.ellipsis,
                                            style: GoogleFonts.inter(fontSize: 13, color: textCol)),
                                      );
                                    }).toList(),
                                    validator: (v) => (v == null || v.isEmpty) ? 'Required' : null,
                                    onChanged: _locationLocked
                                        ? null
                                        : (v) {
                                            if (v != null) {
                                              setState(() {
                                                _lgu = v;
                                                // Barangay list depends on the LGU
                                                if (!_barangaysFor(v).contains(_barangay)) _barangay = '';
                                                _purok = '';
                                                _unlistedPurok = null;
                                                _purokId = null;
                                              });
                                            }
                                          },
                                  )),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),

                        // Row 2: Barangay & Purok
                        ResponsiveFieldRow(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: _labeledField(
                                  'Barangay *',
                                  subtextCol,
                                  DropdownButtonFormField<String>(
                                    // Keyed by LGU so the field resets cleanly when the LGU changes
                                    key: ValueKey('barangay-$_lgu'),
                                    value: _barangay.isEmpty ? null : _barangay,
                                    isExpanded: true,
                                    icon: TropaStyles.dropdownIcon(context),
                                    decoration:
                                        _searchBoxDecoration(null, borderCol, _fieldFill, primaryCol, subtextCol),
                                    dropdownColor: TropaColors.cardOf(context),
                                    hint: Text(
                                      _lgu.isEmpty ? 'Select LGU First' : 'Select Barangay',
                                      style: GoogleFonts.inter(fontSize: 13, color: textCol),
                                    ),
                                    disabledHint: _locationLocked ? _lockedValue(_barangay, textCol) : null,
                                    items: _lgu.isEmpty
                                        ? const []
                                        : _withCurrent(_barangaysFor(_lgu), _barangay).map((b) {
                                            return DropdownMenuItem(
                                              value: b,
                                              child: Text(b,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: GoogleFonts.inter(fontSize: 13, color: textCol)),
                                            );
                                          }).toList(),
                                    validator: (v) => (v == null || v.isEmpty) ? 'Required' : null,
                                    onChanged: _locationLocked
                                        ? null
                                        : (v) {
                                            if (v != null && v != _barangay) {
                                              setState(() {
                                                _barangay = v;
                                                _purok = '';
                                                _unlistedPurok = null;
                                                _purokId = null;
                                              });
                                            }
                                          },
                                  )),
                            ),
                            const SizedBox(width: 28),
                            Expanded(
                              child: _labeledField('Purok *', subtextCol,
                                  _buildPurokDropdown(isDark, borderCol, textCol, primaryCol, subtextCol)),
                            ),
                          ],
                        ),
                        if (_locationLocked) ...[
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Icon(Icons.lock_outline, size: 14, color: subtextCol),
                              const SizedBox(width: 6),
                              Text(
                                  _joiningHousehold
                                      ? 'Location follows the household.'
                                      : 'Location follows the encoding set.',
                                  style: GoogleFonts.inter(fontSize: 11.5, color: subtextCol)),
                              if (!_joiningHousehold) ...[
                                const SizedBox(width: 8),
                                _underlinedLink('Change', subtextCol, _changeEncodingSet),
                              ],
                            ],
                          ),
                        ],
                        const SizedBox(height: 24),

                        // Section 3: Status & Qualifications (status shown as a badge)
                        _buildSectionHeader(
                          'Status & Qualifications',
                          textCol,
                          trailing: [
                            _buildBadge(
                              (_listingStatus.toUpperCase() == 'MEMBER' || _listingStatus.toUpperCase() == 'COOP')
                                  ? 'TROPA MEMBER'
                                  : _listingStatus,
                              primaryCol,
                            ),
                            if (_selectedVoter != null)
                              Text('From voter record', style: GoogleFonts.inter(fontSize: 11, color: subtextCol)),
                          ],
                        ),
                        const SizedBox(height: 14),
                        // Read-only: follows whether a record from the voters table was selected
                        Row(
                          children: [
                            Icon(
                              _isVoter ? Icons.check_box : Icons.check_box_outline_blank,
                              size: 22,
                              color: _isVoter ? primaryCol : subtextCol.withValues(alpha: 0.6),
                            ),
                            const SizedBox(width: 10),
                            Text('Registered Voter', style: GoogleFonts.inter(fontSize: 13, color: textCol)),
                          ],
                        ),
                        Padding(
                          padding: const EdgeInsets.only(left: 32, top: 2),
                          child: Text(
                            _isVoter
                                ? (_selectedVoter != null
                                    ? 'Found in the voters table.'
                                    : 'Saved as a registered voter.')
                                : 'Ticked automatically when a voter record is selected.',
                            style: GoogleFonts.inter(fontSize: 11.5, color: subtextCol),
                          ),
                        ),
                        const SizedBox(height: 28),

                        // Section 4: Household Members / Dependents
                        // (only household leaders can add the rest of their household)
                        if (_isHouseholdLeader) ...[
                          _buildHouseholdMembersSection(
                              isDark, cardBg, borderCol, textCol, subtextCol, inputFill, primaryCol, onPrimaryCol),
                          const SizedBox(height: 20),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              if (_sidebarVisible) _buildSummarySidebar(isDark, borderCol, textCol, subtextCol, primaryCol),
            ],
          ),
        ),

        // Modal Bottom Actions
        Container(
          padding: const EdgeInsets.fromLTRB(28, 16, 28, 20),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: borderCol)),
          ),
          // Wraps onto two lines when the three buttons don't fit (phones)
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: 12,
            runSpacing: 10,
            children: [
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
                  side: BorderSide(color: borderCol),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                onPressed: () => Navigator.of(context).pop(_savedMember),
                child: Text('Cancel', style: GoogleFonts.inter(color: textCol, fontWeight: FontWeight.w500)),
              ),
              if (widget.existing == null)
                // Secondary action: tinted version of the theme colour so it follows the theme
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: primaryCol,
                    backgroundColor: primaryCol.withValues(alpha: 0.08),
                    side: BorderSide(color: primaryCol.withValues(alpha: 0.5)),
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  icon: const Icon(Icons.save_outlined, size: 18),
                  label: const Tooltip(
                    message: 'Ctrl+Shift+S (⌘⇧S on Mac)',
                    child: Text('Save & Add Another'),
                  ),
                  onPressed: _isSaving ? null : _saveAndAddAnother,
                ),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: primaryCol,
                  foregroundColor: onPrimaryCol,
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  elevation: 0,
                ),
                icon: _isSaving
                    ? SizedBox(
                        width: 16, height: 16, child: CircularProgressIndicator(color: onPrimaryCol, strokeWidth: 2))
                    : const Icon(Icons.save, size: 18),
                label: Tooltip(
                  message: 'Ctrl+S (⌘S on Mac)',
                  child: Text(
                    widget.existing == null ? 'Save TROPA Member' : 'Update Profile',
                    style: GoogleFonts.inter(fontWeight: FontWeight.w600),
                  ),
                ),
                onPressed: _isSaving ? null : _saveAndClose,
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ==========================================
  // Helper UI Elements
  // ==========================================

  /// Read-only household name: the generated "… FAMILY" name for a new leader,
  /// otherwise the household this member already belongs to (blank if none).
  Widget _buildHouseholdNameBox(bool isDark, Color borderCol, Color textCol, Color subtextCol) {
    final String name;
    if (widget.presetHousehold != null) {
      name = widget.presetHousehold!.householdName;
    } else if (_createsNewHousehold) {
      name = _generatedHouseholdName;
    } else if (widget.existing != null) {
      name = _selectedHousehold?.householdName ?? '';
    } else {
      name = _isHouseholdLeader ? _generatedHouseholdName : '';
    }
    final active = name.isNotEmpty;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      decoration: BoxDecoration(
        color: active ? _fieldFill : TropaColors.subtleOf(context),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: borderCol),
      ),
      child: Text(
        active ? name : 'Check "Household Leader" to create a household',
        overflow: TextOverflow.ellipsis,
        style: GoogleFonts.inter(fontSize: 13, color: active ? textCol : subtextCol.withValues(alpha: 0.75)),
      ),
    );
  }

  /// Purok options come from the `puroks` table for the selected LGU + barangay.
  /// Shows a locked dropdown's current value (a disabled dropdown otherwise only shows its hint).
  Widget _lockedValue(String value, Color textCol) => Text(value.isEmpty ? '—' : value,
      overflow: TextOverflow.ellipsis, style: GoogleFonts.inter(fontSize: 13, color: textCol.withValues(alpha: 0.7)));

  Widget _buildPurokDropdown(bool isDark, Color borderCol, Color textCol, Color primaryCol, Color subtextCol) {
    final locationId = _locationId;
    final puroksAsync = locationId == null ? null : ref.watch(puroksProvider(locationId));
    final puroks = puroksAsync?.valueOrNull ?? const <({String id, String name})>[];
    final listed = puroks.map((p) => p.name).toList();
    // Once the list has loaded, a purok it doesn't have is cleared so a listed one must be picked.
    // A joined household's purok is locked, so it is kept as is.
    final notListed = !_locationLocked && _purok.isNotEmpty && listed.isNotEmpty && !listed.contains(_purok);
    if (notListed) {
      final cleared = _purok;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _purok != cleared) return;
        setState(() {
          _unlistedPurok = cleared;
          _purok = '';
          _purokId = null;
        });
      });
    }
    final names = notListed ? listed : _withCurrent(listed, _purok);

    final String hint;
    if (_barangay.isEmpty) {
      hint = 'Select Barangay First';
    } else if (puroksAsync == null || puroksAsync.isLoading) {
      hint = locationId == null ? 'No puroks listed' : 'Loading puroks…';
    } else if (puroks.isEmpty) {
      hint = 'No puroks listed';
    } else {
      hint = 'Select Purok';
    }

    return DropdownButtonFormField<String>(
      // Rebuilt per location so a stale selection never leaks across barangays
      key: ValueKey('purok-${locationId ?? _barangay}-${_unlistedPurok ?? ''}'),
      value: _purok.isEmpty || notListed ? null : _purok,
      isExpanded: true,
      icon: TropaStyles.dropdownIcon(context),
      decoration: _searchBoxDecoration(null, borderCol, _fieldFill, primaryCol, subtextCol),
      dropdownColor: TropaColors.cardOf(context),
      menuMaxHeight: 360,
      hint: Text(hint, style: GoogleFonts.inter(fontSize: 13, color: textCol)),
      disabledHint: _locationLocked ? _lockedValue(_purok, textCol) : null,
      items: _barangay.isEmpty
          ? const []
          : names
              .map((n) => DropdownMenuItem(
                    value: n,
                    child: Text(n,
                        overflow: TextOverflow.ellipsis, style: GoogleFonts.inter(fontSize: 13, color: textCol)),
                  ))
              .toList(),
      // Only required when this barangay actually has puroks listed
      validator: (v) => (puroks.isNotEmpty && (v == null || v.isEmpty)) ? 'Required' : null,
      onChanged: _locationLocked
          ? null
          : (v) {
              if (v == null) return;
              setState(() {
                _purok = v;
                _unlistedPurok = null;
                _purokId = null;
                for (final p in puroks) {
                  if (p.name == v) _purokId = p.id;
                }
              });
            },
    );
  }

  /// Year Level dropdown shown for Students (required while visible).
  Widget _buildYearLevelField({
    required String? value,
    required ValueChanged<String> onChanged,
    required bool isDark,
    required Color textCol,
    required Color borderCol,
    required Color primaryCol,
    required Color subtextCol,
  }) {
    return _labeledField(
      'Year Level *',
      subtextCol,
      DropdownButtonFormField<String>(
        value: _yearLevels.contains(value) ? value : null,
        isExpanded: true,
        icon: TropaStyles.dropdownIcon(context),
        decoration: _searchBoxDecoration(null, borderCol, _fieldFill, primaryCol, subtextCol),
        dropdownColor: TropaColors.cardOf(context),
        hint: Text('Select Year Level', style: GoogleFonts.inter(fontSize: 13, color: textCol)),
        items: _yearLevels
            .map((y) =>
                DropdownMenuItem(value: y, child: Text(y, style: GoogleFonts.inter(fontSize: 13, color: textCol))))
            .toList(),
        validator: (v) => (v == null || v.isEmpty) ? 'Required' : null,
        onChanged: (v) {
          if (v != null) onChanged(v);
        },
      ),
    );
  }

  /// Copies the main member's religion (and any "Other…" text) to every household-member row.
  void _applyReligionToAll() {
    setState(() {
      for (final d in _dependentMembers) {
        d.religion = _religion;
        d.religionOtherCtrl.text = _religion == religionOther ? _religionOtherCtrl.text : '';
      }
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('Religion copied to ${_dependentMembers.length} household member'
          '${_dependentMembers.length == 1 ? '' : 's'}'),
    ));
  }

  /// Edit prefill: a stored religion that matches the list (any case) selects it; anything else
  /// selects "Other…" and goes in [otherCtrl].
  static String? _religionChoice(String? stored, TextEditingController otherCtrl) {
    final v = stored?.trim() ?? '';
    if (v.isEmpty) return null;
    for (final r in _religions) {
      if (r.toLowerCase() == v.toLowerCase()) return r;
    }
    otherCtrl.text = v.toUpperCase();
    return religionOther;
  }

  /// What is saved: the list entry, the typed "Other…" text, or null when nothing is chosen.
  static String? _religionValue(String? choice, TextEditingController otherCtrl) {
    if (choice == null) return null;
    if (choice != religionOther) return choice;
    final typed = otherCtrl.text.trim().toUpperCase();
    return typed.isEmpty ? null : typed;
  }

  /// Optional religion dropdown; "Other…" opens a text box under it.
  Widget _buildReligionField({
    required String? value,
    required TextEditingController otherCtrl,
    required ValueChanged<String?> onChanged,
    required Color textCol,
    required Color borderCol,
    required Color fillCol,
    required Color primaryCol,
    required Color subtextCol,
  }) {
    final current = value == religionOther || _religions.contains(value) ? value : null;
    Text item(String t) => Text(t, style: GoogleFonts.inter(fontSize: 13, color: textCol));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _labeledField(
          'Religion',
          subtextCol,
          DropdownButtonFormField<String?>(
            value: current,
            isExpanded: true,
            icon: TropaStyles.dropdownIcon(context),
            decoration: _searchBoxDecoration(null, borderCol, _fieldFill, primaryCol, subtextCol),
            dropdownColor: TropaColors.cardOf(context),
            hint: Text('Select religion',
                style: GoogleFonts.inter(fontSize: 13, color: subtextCol.withValues(alpha: 0.75))),
            items: [
              DropdownMenuItem<String?>(value: null, child: item('—')),
              for (final r in _religions) DropdownMenuItem<String?>(value: r, child: item(r)),
              DropdownMenuItem<String?>(value: religionOther, child: item(religionOther)),
            ],
            onChanged: onChanged,
          ),
        ),
        if (current == religionOther) ...[
          const SizedBox(height: 8),
          _buildTextField(
            controller: otherCtrl,
            label: 'Specify religion',
            hint: 'e.g. UCCP',
            textCol: textCol,
            borderCol: borderCol,
            fillCol: fillCol,
            primaryCol: primaryCol,
          ),
        ],
      ],
    );
  }

  Widget _buildBadge(String text, Color primaryCol) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
      decoration: BoxDecoration(color: primaryCol.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(10)),
      child: Text(text,
          style: GoogleFonts.inter(fontSize: 11, fontWeight: FontWeight.w600, letterSpacing: 0.3, color: primaryCol)),
    );
  }

  Widget _buildSectionHeader(String title, Color textCol, {List<Widget> trailing = const []}) {
    final borderCol = TropaColors.borderOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 10,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              title,
              style: GoogleFonts.inter(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: textCol,
              ),
            ),
            ...trailing,
          ],
        ),
        const SizedBox(height: 10),
        Divider(height: 1, thickness: 1, color: borderCol),
      ],
    );
  }

  Widget _voterSelectButton(VoterSearchResult v, Color primaryCol) => OutlinedButton.icon(
        style: OutlinedButton.styleFrom(
          foregroundColor: primaryCol,
          backgroundColor: primaryCol.withValues(alpha: 0.08),
          side: BorderSide(color: primaryCol.withValues(alpha: 0.25)),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        ),
        icon: const Icon(Icons.person_add_alt_outlined, size: 14),
        label: Text('Select', style: GoogleFonts.inter(fontSize: 11.5, fontWeight: FontWeight.w600)),
        onPressed: () => _selectVoterAndProceed(v),
      );

  Widget _tableHeader(String label, Color subtextCol) {
    return Text(
      label,
      style: GoogleFonts.inter(
        fontSize: 11,
        fontWeight: FontWeight.w700,
        color: subtextCol,
        letterSpacing: 0.5,
      ),
    );
  }

  static List<Map<String, dynamic>> _visibleEncoded(List<Map<String, dynamic>> matches, Set<String> dismissed) =>
      [for (final m in matches) if (!dismissed.contains(m['id'])) m];

  Widget _buildPossibleMatchBanner(
    bool isDark, {
    required List<VoterSearchResult> matches,
    required List<TextEditingController> nameCtrls,
    required VoidCallback onReview,
    required VoidCallback onDismiss,
  }) {
    const amber = Color(0xFFD97706);
    final titleCol = isDark ? const Color(0xFFFCD34D) : const Color(0xFF92400E);
    final bodyCol = isDark ? const Color(0xFFFDE68A) : const Color(0xFFB45309);
    final count = matches.length;
    final typedName = nameCtrls.map((c) => c.text.trim().toUpperCase()).where((n) => n.isNotEmpty).join(' ');

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
      decoration: BoxDecoration(
        color: amber.withValues(alpha: isDark ? 0.14 : 0.07),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: amber.withValues(alpha: 0.5)),
      ),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(color: amber.withValues(alpha: 0.15), shape: BoxShape.circle),
            child: const Icon(Icons.info_outline, size: 18, color: amber),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Possible voter match found!',
                  style: GoogleFonts.inter(fontSize: 13.5, fontWeight: FontWeight.w700, color: titleCol),
                ),
                const SizedBox(height: 3),
                Text(
                  'We found $count record${count == 1 ? '' : 's'} matching "$typedName".',
                  style: GoogleFonts.inter(fontSize: 12, color: bodyCol),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Tooltip(
            message: 'Ctrl+Shift+M (⌘⇧M on Mac)',
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: amber,
                foregroundColor: TropaColors.onColor(amber),
                elevation: 0,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
              ),
              onPressed: onReview,
              child: Text('Review Matches', style: GoogleFonts.inter(fontSize: 12.5, fontWeight: FontWeight.w700)),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            icon: const Icon(Icons.close, size: 18, color: amber),
            tooltip: 'Dismiss',
            onPressed: onDismiss,
          ),
        ],
      ),
    );
  }

  Widget _buildVoterFoundBanner(bool isDark, Color borderCol, Color textCol, Color subtextCol, Color primaryCol) {
    final voter = _selectedVoter!;
    final flag = _blocklistFor(voter.id);
    if (flag != null) return _buildBlocklistedVoterBanner(voter, flag, isDark);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 4, 10),
      decoration: BoxDecoration(
        color: primaryCol.withValues(alpha: isDark ? 0.12 : 0.06),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: primaryCol.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(Icons.how_to_reg_outlined, color: primaryCol, size: 18),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Voter found: ${voter.lastName}, ${voter.firstName} ${voter.middleName ?? ''}'.trim(),
                  style: GoogleFonts.inter(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: primaryCol,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Details pre-filled — review and complete remaining fields.',
                  style: GoogleFonts.inter(
                    fontSize: 11.5,
                    color: primaryCol.withValues(alpha: 0.85),
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            icon: Icon(Icons.close, size: 18, color: primaryCol),
            tooltip: 'Clear and re-search voter',
            onPressed: () {
              setState(() {
                _selectedVoter = null;
                if (widget.existing == null) _isVoter = false;
                _searchFromForm = true;
                _currentStep = MemberFormStep.voterSearch;
              });
            },
          ),
        ],
      ),
    );
  }

  /// The "Voter found" banner for a voter on the blocklist: red, with the reason and the entry.
  Widget _buildBlocklistedVoterBanner(VoterSearchResult voter, VoterFlag flag, bool isDark) {
    final errorCol = TropaColors.errorOf(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 4, 10),
      decoration: BoxDecoration(
        color: errorCol.withValues(alpha: isDark ? 0.12 : 0.05),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: errorCol.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          Icon(Icons.block, color: errorCol, size: 18),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'On the blocklist: ${voter.lastName}, ${voter.firstName} ${voter.middleName ?? ''}'.trim(),
                  style: GoogleFonts.inter(fontSize: 12.5, fontWeight: FontWeight.w600, color: errorCol),
                ),
                const SizedBox(height: 2),
                Text(
                  'HOLD: ${flag.reason ?? 'no reason given'}. Check with an admin before adding this voter.',
                  style: GoogleFonts.inter(fontSize: 11.5, color: errorCol.withValues(alpha: 0.85)),
                ),
              ],
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: errorCol),
            onPressed: () => _openBlocklistEntry(voter.asVoter(isFlagged: true, flagReason: flag.reason)),
            child: const Text('View entry'),
          ),
          IconButton(
            icon: Icon(Icons.close, size: 18, color: errorCol),
            tooltip: 'Clear and re-search voter',
            onPressed: () {
              setState(() {
                _selectedVoter = null;
                if (widget.existing == null) _isVoter = false;
                _searchFromForm = true;
                _currentStep = MemberFormStep.voterSearch;
              });
            },
          ),
        ],
      ),
    );
  }

  Widget _buildHouseholdMembersSection(
    bool isDark,
    Color cardBg,
    Color borderCol,
    Color textCol,
    Color subtextCol,
    Color inputFill,
    Color primaryCol,
    Color onPrimaryCol,
  ) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: borderCol),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.group_add_outlined, color: primaryCol, size: 20),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  'Household Members',
                  style: GoogleFonts.inter(fontSize: 14, fontWeight: FontWeight.w700, color: textCol),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (_dependentMembers.isNotEmpty) ...[
                const SizedBox(width: 6),
                Text('(${_dependentMembers.length})', style: GoogleFonts.inter(fontSize: 12, color: subtextCol)),
              ],
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'They share this household\'s location. Click a folded row to edit it.',
            style: GoogleFonts.inter(fontSize: 11.5, color: subtextCol),
          ),
          const SizedBox(height: 14),
          for (int i = 0; i < _dependentMembers.length; i++) ...[
            _dependentMembers[i].expanded
                ? _buildDependentMemberCard(
                    i, isDark, borderCol, textCol, subtextCol, inputFill, primaryCol, onPrimaryCol)
                : _buildDependentSummaryRow(i, isDark, borderCol, textCol, subtextCol, primaryCol),
            const SizedBox(height: 10),
          ],
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: primaryCol,
              backgroundColor: primaryCol.withValues(alpha: 0.08),
              side: BorderSide(color: primaryCol.withValues(alpha: 0.4)),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            icon: const Icon(Icons.add, size: 18),
            label: Tooltip(
              message: 'Ctrl+Shift+A (⌘⇧A on Mac)',
              child: const Text('Add Household Member', style: TextStyle(fontWeight: FontWeight.w600)),
            ),
            onPressed: _addDependentRow,
          ),
        ],
      ),
    );
  }

  String _dependentDisplayName(DependentMemberData d) {
    final last = d.lastNameCtrl.text.trim().toUpperCase();
    final given = [d.firstNameCtrl.text, d.middleNameCtrl.text]
        .map((n) => n.trim().toUpperCase())
        .where((n) => n.isNotEmpty)
        .join(' ');
    if (last.isEmpty && given.isEmpty) return 'New household member';
    return [last, given].where((n) => n.isNotEmpty).join(', ');
  }

  /// Folded household member: one line with name, age, sectors and year level.
  Widget _buildDependentSummaryRow(
      int index, bool isDark, Color borderCol, Color textCol, Color subtextCol, Color primaryCol) {
    final dep = _dependentMembers[index];
    final problems = _dependentProblems(dep);
    final meta = [
      dep.birthDate != null ? '${_ageOn(dep.birthDate!)} yrs' : 'no birthday',
      if (dep.gender != null) dep.gender!,
      _joinSectors(dep.sectors),
      if (dep.sectors.contains('Student') && dep.yearLevel != null) dep.yearLevel!,
      if (_sectorAgeWarnings(dep.sectors, dep.birthDate).isNotEmpty) 'check sectors',
    ].join(' · ');
    const warn = Color(0xFFD97706);
    void open() => setState(() {
          for (final d in _dependentMembers) {
            d.expanded = false;
          }
          dep.expanded = true;
        });

    return Material(
      key: dep.cardKey,
      color: TropaColors.cardOf(context),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: problems.isNotEmpty ? warn.withValues(alpha: 0.6) : borderCol),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: open,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
          child: Row(
            children: [
              _memberTag('#${index + 1}', primaryCol),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  _dependentDisplayName(dep),
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.inter(fontSize: 13, fontWeight: FontWeight.w600, color: textCol),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  problems.isNotEmpty ? 'Missing ${problems.join(', ')}' : meta,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.inter(fontSize: 12, color: problems.isNotEmpty ? warn : subtextCol),
                ),
              ),
              if (_visibleEncoded(dep.encodedMatches, dep.encodedDismissed).isNotEmpty)
                Tooltip(
                  message: 'Possibly encoded already: open to check',
                  child: Icon(Icons.warning_amber_rounded, size: 18, color: TropaColors.errorOf(context)),
                ),
              if (dep.possibleMatches.isNotEmpty)
                Tooltip(
                  message: 'Possible voter match: open to review',
                  child: Icon(Icons.info_outline, size: 18, color: warn),
                ),
              IconButton(
                icon: Icon(Icons.edit_outlined, size: 18, color: subtextCol),
                tooltip: 'Edit',
                onPressed: open,
              ),
              IconButton(
                icon: Icon(Icons.delete_outline, size: 18, color: subtextCol),
                tooltip: 'Remove',
                onPressed: () => _removeDependentRow(index),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _memberTag(String text, Color primaryCol) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(color: primaryCol.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(4)),
      child: Text(text, style: TropaText.badge(primaryCol)),
    );
  }

  /// Ctrl+Shift+M (⌘⇧M on Mac) opens "Review Matches": the household-member card being edited if it has
  /// matches, else the main member's, else the first household member that has some.
  void _reviewMatchesFromShortcut() {
    bool inCard(DependentMemberData dep) {
      var found = false;
      FocusManager.instance.primaryFocus?.context?.visitAncestorElements((e) {
        found = e.widget.key == dep.cardKey;
        return !found;
      });
      return found;
    }

    for (final dep in _dependentMembers) {
      if (dep.possibleMatches.isNotEmpty && inCard(dep)) return _reviewDependentMatches(dep);
    }
    if (_selectedVoter == null && _possibleMatches.isNotEmpty) return _reviewPossibleMatches();
    for (final dep in _dependentMembers) {
      if (dep.possibleMatches.isNotEmpty) return _reviewDependentMatches(dep);
    }
  }

  /// Folds a household-member card. Focus leaves first so a typed short birth year is committed.
  void _finishDependent(DependentMemberData dep) {
    FocusManager.instance.primaryFocus?.unfocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _dependentMembers.contains(dep)) setState(() => dep.expanded = false);
    });
  }

  Widget _buildDependentMemberCard(
    int index,
    bool isDark,
    Color borderCol,
    Color textCol,
    Color subtextCol,
    Color inputFill,
    Color primaryCol,
    Color onPrimaryCol,
  ) {
    final dep = _dependentMembers[index];
    final hasMore = dep.trucareMember || dep.phicMember;
    final moreOpen = dep.showMore || hasMore;

    // Enter in any of this card's text fields acts like Done
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        final enter = event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter;
        final inTextField = FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>() != null;
        if (event is! KeyDownEvent || !enter || !inTextField) return KeyEventResult.ignored;
        _finishDependent(dep);
        return KeyEventResult.handled;
      },
      child: Container(
      key: dep.cardKey,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: TropaColors.cardOf(context),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: primaryCol.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _memberTag('TROPA MEMBER #${index + 1}', primaryCol),
              Row(
                children: [
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: primaryCol,
                      side: BorderSide(color: primaryCol.withValues(alpha: 0.4)),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                    ),
                    icon: const Icon(Icons.search, size: 14),
                    label: const Text('Search Voter', style: TextStyle(fontSize: 11)),
                    onPressed: () => _searchVoterForDependent(index),
                  ),
                  const SizedBox(width: 6),
                  TextButton(
                    style: TextButton.styleFrom(
                        foregroundColor: primaryCol, padding: const EdgeInsets.symmetric(horizontal: 10)),
                    onPressed: () => _finishDependent(dep),
                    child: const Text('Done', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  ),
                  IconButton(
                    icon: Icon(Icons.delete_outline, size: 18, color: subtextCol),
                    tooltip: 'Remove',
                    onPressed: () => _removeDependentRow(index),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (dep.possibleMatches.isNotEmpty) ...[
            _buildPossibleMatchBanner(
              isDark,
              matches: dep.possibleMatches,
              nameCtrls: [dep.firstNameCtrl, dep.middleNameCtrl, dep.lastNameCtrl],
              onReview: () => _reviewDependentMatches(dep),
              onDismiss: () => setState(() => dep.possibleMatches = []),
            ),
            const SizedBox(height: 12),
          ],

          // Row 1: Last Name, First Name, Middle Name, Birthday
          ResponsiveFieldRow(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _buildTextField(
                  controller: dep.lastNameCtrl,
                  focusNode: dep.lastNameFocus,
                  label: 'Last Name *',
                  textCol: textCol,
                  borderCol: borderCol,
                  fillCol: inputFill,
                  primaryCol: primaryCol,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _buildTextField(
                  controller: dep.firstNameCtrl,
                  focusNode: dep.firstNameFocus,
                  label: 'First Name *',
                  textCol: textCol,
                  borderCol: borderCol,
                  fillCol: inputFill,
                  primaryCol: primaryCol,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _buildTextField(
                  controller: dep.middleNameCtrl,
                  label: 'Middle Name',
                  textCol: textCol,
                  borderCol: borderCol,
                  fillCol: inputFill,
                  primaryCol: primaryCol,
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 100,
                child: _buildSuffixDropdown(
                  value: dep.suffix,
                  onChanged: (v) => setState(() => dep.suffix = v),
                  textCol: textCol,
                  borderCol: borderCol,
                  primaryCol: primaryCol,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _buildDatePickerField(
                  label: 'Birthday *',
                  date: dep.birthDate,
                  focusNode: dep.birthDateFocus,
                  hint: 'mm/dd/yyyy',
                  isBirthDate: true,
                  onRangeError: (bad) => setState(() => dep.birthdayInvalid = bad),
                  onDateSelected: (d) => setState(() {
                    dep.birthDate = d;
                    _applyDependentSeniorRule(dep);
                  }),
                  onCleared: () => setState(() => dep.birthDate = null),
                  textCol: textCol,
                  borderCol: borderCol,
                  fillCol: inputFill,
                  primaryCol: primaryCol,
                ),
              ),
            ],
          ),
          if (_visibleEncoded(dep.encodedMatches, dep.encodedDismissed) case final shown when shown.isNotEmpty) ...[
            const SizedBox(height: 12),
            _EncodedMatchesBanner(
              matches: shown,
              onNotSame: (id) => setState(() => dep.encodedDismissed.add(id)),
            ),
          ],
          const SizedBox(height: 14),

          // Row 2: Contact No., Gender (membership date is the leader's, set on save)
          ResponsiveFieldRow(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _buildTextField(
                  controller: dep.contactCtrl,
                  label: 'Contact No.',
                  upperCase: false,
                  hint: '0917 123 4567',
                  inputFormatters: [_PhMobileFormatter()],
                  keyboardType: TextInputType.phone,
                  validator: _contactError,
                  textCol: textCol,
                  borderCol: borderCol,
                  fillCol: inputFill,
                  primaryCol: primaryCol,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _buildReligionField(
                  value: dep.religion,
                  otherCtrl: dep.religionOtherCtrl,
                  onChanged: (v) => setState(() => dep.religion = v),
                  textCol: textCol,
                  borderCol: borderCol,
                  fillCol: inputFill,
                  primaryCol: primaryCol,
                  subtextCol: subtextCol,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _buildGenderField(
                  // Keyed per row so each card keeps its own field state
                  key: ValueKey('gender-${identityHashCode(dep)}'),
                  value: dep.gender,
                  onChanged: (g) => setState(() => dep.gender = g),
                  textCol: textCol,
                  borderCol: borderCol,
                  primaryCol: primaryCol,
                  subtextCol: subtextCol,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),

          // Sector chips (more than one can apply, e.g. Student + PWD)
          Text('Sector', style: GoogleFonts.inter(fontSize: 11.5, fontWeight: FontWeight.w500, color: subtextCol)),
          const SizedBox(height: 8),
          _buildSectorChips(
            selected: dep.sectors,
            onToggle: (sector, selected) => _setDependentSector(dep, sector, selected),
            textCol: textCol,
            borderCol: borderCol,
            primaryCol: primaryCol,
          ),
          _buildSectorWarnings(_sectorAgeWarnings(dep.sectors, dep.birthDate)),
          const SizedBox(height: 14),

          // Row 3 (only when needed): Year Level (students), PHIC No.
          if (dep.sectors.contains('Student')) ...[
            const SizedBox(height: 14),
            ResponsiveFieldRow(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _buildYearLevelField(
                    value: dep.yearLevel,
                    onChanged: (v) => setState(() => dep.yearLevel = v),
                    isDark: isDark,
                    textCol: textCol,
                    borderCol: borderCol,
                    primaryCol: primaryCol,
                    subtextCol: subtextCol,
                  ),
                ),
                const SizedBox(width: 10),
                const Expanded(flex: 3, child: SizedBox.shrink()),
              ],
            ),
          ],
          if (moreOpen) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 24,
              runSpacing: 8,
              children: [
                _buildCheckbox(
                  label: 'TRU Care',
                  value: dep.trucareMember,
                  onChanged: (v) => setState(() => dep.trucareMember = v ?? false),
                  textCol: textCol,
                  primaryCol: primaryCol,
                  onPrimaryCol: onPrimaryCol,
                ),
                _buildCheckbox(
                  label: 'PhilHealth Member',
                  value: dep.phicMember,
                  onChanged: (v) {
                    setState(() => dep.phicMember = v ?? false);
                    if (dep.phicMember) _focusNextFrame(dep.phicNoFocus);
                  },
                  textCol: textCol,
                  primaryCol: primaryCol,
                  onPrimaryCol: onPrimaryCol,
                ),
              ],
            ),
            if (dep.phicMember) ...[
              const SizedBox(height: 12),
              ResponsiveFieldRow(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: _buildTextField(
                      controller: dep.phicNoCtrl,
                      focusNode: dep.phicNoFocus,
                      label: 'PhilHealth (PHIC) No.',
                      upperCase: false,
                      hint: '00-000000000-0',
                      keyboardType: TextInputType.number,
                      inputFormatters: [_PhicFormatter()],
                      textCol: textCol,
                      borderCol: borderCol,
                      fillCol: inputFill,
                      primaryCol: primaryCol,
                    ),
                  ),
                  const SizedBox(width: 10),
                  const Expanded(flex: 3, child: SizedBox.shrink()),
                ],
              ),
            ],
          ],
          const SizedBox(height: 8),
          _buildMoreDetailsLink(
            open: moreOpen,
            canClose: !hasMore,
            onTap: () => setState(() => dep.showMore = !moreOpen),
            primaryCol: primaryCol,
            subtextCol: subtextCol,
          ),
        ],
      ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Layout helpers: sector chips, "More details" link (household members), photo picker, sidebar
  // ---------------------------------------------------------------------------

  /// Male / Female toggle (single choice, required) with the form's red error text.
  Widget _buildGenderField({
    Key? key,
    required String? value,
    required ValueChanged<String> onChanged,
    required Color textCol,
    required Color borderCol,
    required Color primaryCol,
    required Color subtextCol,
  }) {
    return FormField<String>(
      // Re-created whenever the choice changes, so a picked value clears the "Required" error
      key: ValueKey('$key|$value'),
      initialValue: value,
      validator: (v) => v == null ? 'Required' : null,
      builder: (field) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Gender *', style: GoogleFonts.inter(fontSize: 11.5, fontWeight: FontWeight.w500, color: subtextCol)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              children: _genders.map((g) {
                final on = value == g;
                return ChoiceChip(
                  label: Text(g),
                  selected: on,
                  onSelected: (_) => onChanged(g),
                  showCheckmark: true,
                  checkmarkColor: primaryCol,
                  labelStyle:
                      GoogleFonts.inter(fontSize: 12.5, fontWeight: FontWeight.w500, color: on ? primaryCol : textCol),
                  backgroundColor: _fieldFill,
                  selectedColor: primaryCol.withValues(alpha: 0.1),
                  side: BorderSide(
                    color: field.hasError
                        ? TropaColors.errorOf(context)
                        : (on ? primaryCol.withValues(alpha: 0.45) : borderCol),
                  ),
                  shape: const StadiumBorder(),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                );
              }).toList(),
            ),
            if (field.hasError)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child:
                    Text(field.errorText!, style: GoogleFonts.inter(fontSize: 11, color: TropaColors.errorOf(context))),
              ),
          ],
        );
      },
    );
  }

  Widget _buildSectorChips({
    required Set<String> selected,
    required void Function(String sector, bool selected) onToggle,
    required Color textCol,
    required Color borderCol,
    required Color primaryCol,
  }) {
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: _sectorOptions.map((sector) {
        final on = selected.contains(sector);
        return FilterChip(
          label: Text(sector),
          selected: on,
          onSelected: (v) => onToggle(sector, v),
          showCheckmark: true,
          checkmarkColor: primaryCol,
          labelStyle: GoogleFonts.inter(fontSize: 12.5, fontWeight: FontWeight.w500, color: on ? primaryCol : textCol),
          backgroundColor: _fieldFill,
          selectedColor: primaryCol.withValues(alpha: 0.1),
          side: BorderSide(color: on ? primaryCol.withValues(alpha: 0.45) : borderCol),
          shape: const StadiumBorder(),
          visualDensity: VisualDensity.compact,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        );
      }).toList(),
    );
  }

  Widget _buildMoreDetailsLink({
    required bool open,
    required bool canClose,
    required VoidCallback onTap,
    required Color primaryCol,
    required Color subtextCol,
  }) {
    if (open && !canClose) return const SizedBox.shrink();
    return TextButton.icon(
      style: TextButton.styleFrom(
        foregroundColor: primaryCol,
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      onPressed: onTap,
      icon: Icon(open ? Icons.remove : Icons.add, size: 16),
      label: Text(
        open ? 'Fewer details' : 'More details (PhilHealth, TRU Care)',
        style: GoogleFonts.inter(fontSize: 12, fontWeight: FontWeight.w600),
      ),
    );
  }

  /// ID photo beside the personal details.
  Widget _buildPhotoPicker(bool isDark, Color borderCol, Color textCol, Color subtextCol, Color primaryCol) {
    final hasExisting = widget.existing?.profilePictureUrl != null;
    final initials = [_firstNameCtrl.text, _lastNameCtrl.text]
        .map((n) => n.trim())
        .where((n) => n.isNotEmpty)
        .map((n) => n[0].toUpperCase())
        .join();
    return Container(
      width: 150,
      padding: const EdgeInsets.fromLTRB(10, 16, 10, 12),
      decoration: BoxDecoration(
        color: TropaColors.chipOf(context),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderCol),
      ),
      child: Column(
        children: [
          CircleAvatar(
            radius: 36,
            backgroundColor: primaryCol.withValues(alpha: 0.12),
            backgroundImage: _avatarBytes != null
                ? MemoryImage(_avatarBytes!)
                : (hasExisting ? NetworkImage(widget.existing!.profilePictureUrl!) as ImageProvider : null),
            child: (_avatarBytes == null && !hasExisting)
                ? (initials.isNotEmpty
                    ? Text(initials,
                        style: GoogleFonts.inter(fontSize: 20, fontWeight: FontWeight.w700, color: primaryCol))
                    : Icon(Icons.person_outline, size: 30, color: primaryCol))
                : null,
          ),
          const SizedBox(height: 10),
          Text('ID Photo', style: GoogleFonts.inter(fontSize: 12, fontWeight: FontWeight.w600, color: textCol)),
          const SizedBox(height: 2),
          Text(
            _avatarName ?? 'JPG or PNG, compressed on device',
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: GoogleFonts.inter(fontSize: 10.5, color: subtextCol),
          ),
          const SizedBox(height: 10),
          // Click-only: Tab skips the photo so keyboard encoding goes straight to the fields
          ExcludeFocus(
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                foregroundColor: primaryCol,
                side: BorderSide(color: primaryCol.withValues(alpha: 0.4)),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                minimumSize: Size.zero,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: _isUploadingPhoto ? null : _pickAvatar,
              child: _isUploadingPhoto
                  ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                  : Text(_avatarBytes != null || hasExisting ? 'Change' : 'Browse',
                      style: GoogleFonts.inter(fontSize: 12, fontWeight: FontWeight.w600)),
            ),
          ),
        ],
      ),
    );
  }

  /// The chosen barangay's dues starting month (`YYYY-MM`) for a new member, or null. New members
  /// always get it (Settings › Locations & Barangays); editing a member keeps their own date.
  String? get _barangayStartMonth => widget.existing != null
      ? null
      : startMonthFor(ref.read(barangayStartMonthsProvider).value ?? const {}, _lgu, _barangay);

  /// The membership date to save: the barangay's starting month when it has one.
  DateTime? get _effectiveMembershipDate {
    final month = parseMonthKey(_barangayStartMonth);
    return month == null ? _membershipDate : DateTime(month ~/ 12, month % 12 + 1, 1);
  }

  /// Everything still blocking a save, in plain words (sidebar checklist).
  List<({String label, bool done})> get _saveChecklist {
    final hasName = _lastNameCtrl.text.trim().isNotEmpty && _firstNameCtrl.text.trim().isNotEmpty;
    return [
      (label: 'Last and first name', done: hasName),
      (label: 'Birthday', done: _birthDate != null),
      (label: 'Gender', done: _gender != null),
      if (_selectedSectors.contains('Student')) (label: 'Year level', done: _yearLevel != null),
      (label: 'LGU and barangay', done: _lgu.isNotEmpty && _barangay.isNotEmpty),
      if (_purok.isEmpty && _unlistedPurok != null)
        (label: 'Purok: "$_unlistedPurok" isn\'t in $_barangay\'s list, pick a listed purok', done: false)
      else
        (label: 'Purok', done: _purok.isNotEmpty),
      if (_isHouseholdLeader)
        for (var i = 0; i < _dependentMembers.length; i++)
          if (_dependentProblems(_dependentMembers[i]).isNotEmpty)
            (label: 'Member #${i + 1}: ${_dependentProblems(_dependentMembers[i]).join(', ')}', done: false),
    ];
  }

  Widget _buildSummarySidebar(bool isDark, Color borderCol, Color textCol, Color subtextCol, Color primaryCol) {
    const warn = Color(0xFFD97706);
    final name = [
      _lastNameCtrl.text.trim().toUpperCase(),
      [_firstNameCtrl.text, _middleNameCtrl.text]
          .map((n) => n.trim().toUpperCase())
          .where((n) => n.isNotEmpty)
          .join(' ')
    ].where((n) => n.isNotEmpty).join(', ');
    final ageText = _birthDate != null ? '${_ageOn(_birthDate!)} yrs' : 'No birthday yet';
    final householdName = widget.presetHousehold?.householdName ??
        (widget.existing != null
            ? _selectedHousehold?.householdName
            : (_isHouseholdLeader ? _generatedHouseholdName : null));
    final checklist = _saveChecklist;

    Widget heading(String t) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(t.toUpperCase(),
              style: GoogleFonts.inter(
                  fontSize: 10.5, fontWeight: FontWeight.w600, letterSpacing: 0.8, color: subtextCol)),
        );
    Widget kv(String k, String v) => Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(width: 72, child: Text(k, style: GoogleFonts.inter(fontSize: 12, color: subtextCol))),
              Expanded(child: Text(v.isEmpty ? '—' : v, style: GoogleFonts.inter(fontSize: 12, color: textCol))),
            ],
          ),
        );

    return Container(
      width: 290,
      decoration: BoxDecoration(
        color: TropaColors.subtleOf(context),
        border: Border(left: BorderSide(color: borderCol)),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            heading('Member'),
            Text(name.isEmpty ? 'New member' : name,
                style: GoogleFonts.inter(fontSize: 14, fontWeight: FontWeight.w700, color: textCol)),
            const SizedBox(height: 2),
            Text([ageText, if (_gender != null) _gender!, _joinSectors(_selectedSectors)].join(' · '),
                style: GoogleFonts.inter(fontSize: 12, color: subtextCol)),
            const SizedBox(height: 20),
            heading('Location'),
            kv('LGU', _lgu),
            kv('Barangay', _barangay),
            kv('Purok', _purok),
            const SizedBox(height: 16),
            heading('Household'),
            Text(householdName ?? 'Not a household leader',
                style: GoogleFonts.inter(fontSize: 12, fontWeight: FontWeight.w600, color: textCol)),
            if (_isHouseholdLeader) ...[
              const SizedBox(height: 6),
              for (final d in _dependentMembers)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    children: [
                      Expanded(
                          child: Text(_dependentDisplayName(d),
                              overflow: TextOverflow.ellipsis, style: GoogleFonts.inter(fontSize: 12, color: textCol))),
                      Text(d.birthDate != null ? '${_ageOn(d.birthDate!)}' : '—',
                          style: GoogleFonts.inter(fontSize: 12, color: subtextCol)),
                    ],
                  ),
                ),
              if (_dependentMembers.isEmpty)
                Text('No household members added', style: GoogleFonts.inter(fontSize: 12, color: subtextCol)),
            ],
            const SizedBox(height: 20),
            heading('Before saving'),
            for (final name in [
              if (_blocklistFor(_selectedVoter?.id) != null) 'This voter',
              for (final d in _isHouseholdLeader ? _dependentMembers : const <DependentMemberData>[])
                if (_blocklistFor(d.voterId) != null) _dependentDisplayName(d),
            ])
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.block, size: 15, color: TropaColors.errorOf(context)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text('$name is on the blocklist (HOLD)',
                          style: GoogleFonts.inter(
                              fontSize: 12, fontWeight: FontWeight.w600, color: TropaColors.errorOf(context))),
                    ),
                  ],
                ),
              ),
            for (final item in checklist)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(item.done ? Icons.check_circle : Icons.radio_button_unchecked,
                        size: 15, color: item.done ? const Color(0xFF1F7A4D) : warn),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(item.label,
                          style: GoogleFonts.inter(fontSize: 12, color: item.done ? subtextCol : textCol)),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  static String? _blankToNull(String? s) => (s == null || s.isEmpty) ? null : s;

  /// Suffix picker (none, JR., SR., II, …). A stored value outside the list is kept as an option.
  Widget _buildSuffixDropdown({
    required String? value,
    required ValueChanged<String?> onChanged,
    required Color textCol,
    required Color borderCol,
    required Color primaryCol,
  }) {
    final subtextCol = TropaColors.textMedium(context);
    final style = GoogleFonts.inter(fontSize: 13, color: textCol);
    final options = _withCurrent(memberSuffixes, value ?? '');
    return _labeledField(
      'Suffix',
      subtextCol,
      // Type to pick while the field is focused: J -> JR., S -> SR., I -> II / III / IV (press
      // again to cycle), V -> V; Backspace or Delete clears it.
      Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (node, e) {
          if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
          if (e.logicalKey == LogicalKeyboardKey.backspace || e.logicalKey == LogicalKeyboardKey.delete) {
            if (value != null) onChanged(null);
            return KeyEventResult.handled;
          }
          final ch = e.character?.toUpperCase();
          if (ch == null || ch.length != 1 || !RegExp('[A-Z]').hasMatch(ch)) return KeyEventResult.ignored;
          final matches = options.where((s) => s.startsWith(ch)).toList();
          if (matches.isEmpty) return KeyEventResult.handled;
          final next = matches[(matches.indexOf(value ?? '') + 1) % matches.length];
          if (next != value) onChanged(next);
          return KeyEventResult.handled;
        },
        child: DropdownButtonFormField<String?>(
        value: value,
        isExpanded: true,
        icon: TropaStyles.dropdownIcon(context),
        decoration: _searchBoxDecoration(null, borderCol, _fieldFill, primaryCol, subtextCol),
        dropdownColor: TropaColors.cardOf(context),
        items: [
          DropdownMenuItem<String?>(value: null, child: Text('None', style: style.copyWith(color: subtextCol))),
          for (final s in options)
            DropdownMenuItem<String?>(value: s, child: Text(s, overflow: TextOverflow.ellipsis, style: style)),
        ],
        onChanged: onChanged,
      ),
      ),
    );
  }

  Widget _buildTextField({
    required TextEditingController controller,
    FocusNode? focusNode,
    required String label,
    String? hint,
    String? Function(String?)? validator,
    List<TextInputFormatter>? inputFormatters,
    TextInputType? keyboardType,
    bool upperCase = true,
    required Color textCol,
    required Color borderCol,
    required Color fillCol,
    required Color primaryCol,
  }) {
    final subtextCol = TropaColors.textMedium(context);
    return _labeledField(
      label,
      subtextCol,
      TextFormField(
        controller: controller,
        focusNode: focusNode,
        style: GoogleFonts.inter(fontSize: 13, color: textCol),
        decoration: _searchBoxDecoration(hint, borderCol, _fieldFill, primaryCol, subtextCol),
        validator: validator,
        inputFormatters: [if (upperCase) const UpperCaseFormatter(), ...?inputFormatters],
        textCapitalization: upperCase ? TextCapitalization.characters : TextCapitalization.none,
        keyboardType: keyboardType,
      ),
    );
  }

  Widget _buildDatePickerField({
    required String label,
    required DateTime? date,
    required String hint,
    required ValueChanged<DateTime> onDateSelected,
    VoidCallback? onCleared,
    bool isBirthDate = false,
    ValueChanged<bool>? onRangeError,
    FocusNode? focusNode,
    required Color textCol,
    required Color borderCol,
    required Color fillCol,
    required Color primaryCol,
  }) {
    final subtextCol = TropaColors.textMedium(context);

    return _labeledField(
      label,
      subtextCol,
      _TypeableDateField(
        date: date,
        hint: hint,
        isRequired: label.trim().endsWith('*'),
        decoration: _searchBoxDecoration(hint, borderCol, _fieldFill, primaryCol, subtextCol),
        textStyle: GoogleFonts.inter(fontSize: 13, color: textCol),
        iconColor: textCol,
        onDateSelected: onDateSelected,
        onCleared: onCleared,
        isBirthDate: isBirthDate,
        onRangeError: onRangeError,
        focusNode: focusNode,
      ),
    );
  }

  Widget _buildCheckbox({
    required String label,
    required bool value,
    required ValueChanged<bool?> onChanged,
    required Color textCol,
    required Color primaryCol,
    required Color onPrimaryCol,
  }) {
    return InkWell(
      onTap: () => onChanged(!value),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 22,
            height: 22,
            child: Checkbox(
              value: value,
              activeColor: primaryCol,
              checkColor: onPrimaryCol,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
              onChanged: onChanged,
            ),
          ),
          const SizedBox(width: 10),
          Text(label, style: GoogleFonts.inter(fontSize: 13, color: textCol)),
        ],
      ),
    );
  }

  Widget _buildSmallCheckbox({
    required String label,
    required bool value,
    required ValueChanged<bool?> onChanged,
    required Color textCol,
    required Color primaryCol,
    required Color onPrimaryCol,
  }) {
    return InkWell(
      onTap: () => onChanged(!value),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: Checkbox(
              value: value,
              activeColor: primaryCol,
              checkColor: onPrimaryCol,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
              onChanged: onChanged,
            ),
          ),
          const SizedBox(width: 4),
          Text(label, style: GoogleFonts.inter(fontSize: 11, color: textCol)),
        ],
      ),
    );
  }

  Color get _fieldFill => TropaColors.fieldFillOf(context);
}

/// Date box that accepts typing (mm/dd/yyyy, slashes added automatically)
/// or picking from the calendar button.
class _TypeableDateField extends StatefulWidget {
  final DateTime? date;
  final String hint;
  final bool isRequired;
  final InputDecoration decoration;
  final TextStyle textStyle;
  final Color iconColor;
  final ValueChanged<DateTime> onDateSelected;
  final VoidCallback? onCleared;
  // Birthday mode: only dates before today and at most 100 years ago
  final bool isBirthDate;
  final ValueChanged<bool>? onRangeError;
  // Owned by the caller when it needs to focus the box (e.g. birthday after a voter is picked)
  final FocusNode? focusNode;

  const _TypeableDateField({
    required this.date,
    required this.hint,
    required this.isRequired,
    required this.decoration,
    required this.textStyle,
    required this.iconColor,
    required this.onDateSelected,
    this.onCleared,
    this.isBirthDate = false,
    this.onRangeError,
    this.focusNode,
  });

  @override
  State<_TypeableDateField> createState() => _TypeableDateFieldState();
}

class _TypeableDateFieldState extends State<_TypeableDateField> {
  static final _format = DateFormat('MM/dd/yyyy');
  static final _firstDate = DateTime(1900);
  static final _lastDate = DateTime(2100);

  late final TextEditingController _ctrl = TextEditingController(text: _fmt(widget.date));
  final _fieldKey = GlobalKey<FormFieldState<String>>();
  late final FocusNode _focus = widget.focusNode ?? FocusNode();
  bool _hasError = false;

  @override
  void initState() {
    super.initState();
    // Leaving the box with a partial or wrong date flags it right away
    _focus.addListener(() {
      if (_focus.hasFocus || _ctrl.text.isEmpty) return;
      _expandShortYear();
      _check();
    });
  }

  /// mm/dd/yy -> mm/dd/yyyy once the user is done typing (leaves the box or presses Enter).
  /// Birthdays take the latest century that keeps the date in the past (96 -> 1996, 05 -> 2005);
  /// other dates use 20yy.
  void _expandShortYear() {
    final m = RegExp(r'^(\d\d)/(\d\d)/(\d\d)$').firstMatch(_ctrl.text);
    if (m == null) return;
    final yy = int.parse(m.group(3)!);
    var year = 2000 + yy;
    if (widget.isBirthDate) {
      final candidate = _parse('${m.group(1)}/${m.group(2)}/$year');
      if (candidate == null || !candidate.isBefore(_today)) year -= 100;
    }
    final text = '${m.group(1)}/${m.group(2)}/$year';
    _ctrl.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    _handleText(text);
  }

  /// Reports the typed text to the form: a valid date is kept, an out-of-range one is dropped.
  void _handleText(String text) {
    final d = _parse(text);
    final outOfRange = d != null && _rangeError(d) != null;
    widget.onRangeError?.call(outOfRange);
    if (d != null && !outOfRange) {
      widget.onDateSelected(d);
    } else if (text.isEmpty || outOfRange) {
      // Out-of-range birthdays aren't kept, so age-based rules never see them
      widget.onCleared?.call();
    }
  }

  /// Re-runs this field's check so the red border and message update live.
  void _check() {
    final ok = _fieldKey.currentState?.validate() ?? true;
    if (mounted && _hasError == ok) setState(() => _hasError = !ok);
  }

  static String _fmt(DateTime? d) => d == null ? '' : _format.format(d);

  /// Strict mm/dd/yyyy parse within range; null if incomplete or not a real date (e.g. 02/30).
  static DateTime? _parse(String text) {
    if (text.length != 10) return null;
    try {
      final d = _format.parseStrict(text);
      return (d.isBefore(_firstDate) || d.isAfter(_lastDate)) ? null : d;
    } catch (_) {
      return null;
    }
  }

  @override
  void didUpdateWidget(covariant _TypeableDateField old) {
    super.didUpdateWidget(old);
    // Only react when the date changed from outside (calendar, voter record, form reset);
    // never overwrite what the user is typing.
    if (widget.date == old.date) return;
    final parsed = _parse(_ctrl.text);
    String? next;
    if (widget.date != null && parsed != widget.date) {
      next = _fmt(widget.date);
    } else if (widget.date == null && parsed != null && _rangeError(parsed) == null) {
      // Cleared from outside (e.g. "Save & Add Another"); keep an out-of-range entry so its error shows
      next = '';
    }
    if (next == null) return;
    final text = next;
    // Changing the text notifies the Form, which mustn't happen mid-build
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _ctrl.text != text) _ctrl.text = text;
    });
  }

  @override
  void dispose() {
    _ctrl.dispose();
    if (widget.focusNode == null) _focus.dispose();
    super.dispose();
  }

  static DateTime get _today => phToday();

  /// Why a complete, real date isn't acceptable here (birthday mode only); null when it's fine.
  String? _rangeError(DateTime d) {
    if (!widget.isBirthDate) return null;
    if (!d.isBefore(_today)) return 'Birthday must be before today';
    if (_MemberFormDialogState._ageOn(d) > 100) return 'Check the year: that makes them over 100';
    return null;
  }

  Future<void> _openCalendar() async {
    final yesterday = _today.subtract(const Duration(days: 1));
    final first = widget.isBirthDate ? DateTime(_today.year - 100, _today.month, _today.day) : _firstDate;
    final last = widget.isBirthDate ? yesterday : _lastDate;
    var initial =
        _parse(_ctrl.text) ?? widget.date ?? (widget.isBirthDate ? DateTime(_today.year - 30, 1, 1) : phToday());
    if (initial.isBefore(first)) initial = first;
    if (initial.isAfter(last)) initial = last;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
    );
    if (picked != null) {
      _ctrl.text = _fmt(picked);
      widget.onRangeError?.call(false);
      widget.onDateSelected(picked);
      _check();
    }
  }

  @override
  Widget build(BuildContext context) {
    final errorCol = TropaColors.errorOf(context);
    final showError = _hasError || (_fieldKey.currentState?.hasError ?? false);
    return TextFormField(
      key: _fieldKey,
      controller: _ctrl,
      focusNode: _focus,
      style: widget.textStyle,
      keyboardType: TextInputType.datetime,
      inputFormatters: [_DateSlashFormatter()],
      decoration: widget.decoration.copyWith(
        suffixIcon: IconButton(
          icon: Icon(showError ? Icons.event_busy_outlined : Icons.calendar_today_outlined,
              size: 18, color: showError ? errorCol : widget.iconColor),
          tooltip: 'Pick from calendar',
          onPressed: _openCalendar,
        ),
      ),
      onChanged: (text) {
        _handleText(text);
        // Complete dates are checked immediately; partial ones once the box loses focus
        if (text.length == 10 || _hasError) _check();
      },
      onFieldSubmitted: (_) {
        _expandShortYear();
        _check();
      },
      validator: (text) {
        final t = text ?? '';
        // Still typing: don't nag about an unfinished date
        if (_focus.hasFocus && t.isNotEmpty && t.length < 10) return null;
        if (t.isEmpty) return widget.isRequired ? 'Required' : null;
        final d = _parse(t);
        if (d == null) return 'Enter a valid date (mm/dd/yyyy)';
        return _rangeError(d);
      },
    );
  }
}

/// Keeps only digits and inserts slashes: 10141953 -> 10/14/1953.
class _DateSlashFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    var digits = newValue.text.replaceAll(RegExp(r'\D'), '');
    if (digits.length > 8) digits = digits.substring(0, 8);
    final buf = StringBuffer();
    for (var i = 0; i < digits.length; i++) {
      if (i == 2 || i == 4) buf.write('/');
      buf.write(digits[i]);
    }
    final text = buf.toString();
    return TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
  }
}

/// PhilHealth number input: digits only, max 12, shown as 15-025721285-7.
class _PhicFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final text = newValue.text.replaceAll(RegExp(r'\D'), '').isEmpty ? '' : _MemberFormDialogState._formatPhic(newValue.text);
    return TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
  }
}

/// PH mobile input: digits only, +63/63/9 prefixes become 09, max 11 digits, shown as 0917 123 4567.
class _PhMobileFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    var digits = _MemberFormDialogState._phMobileDigits(newValue.text);
    if (digits.length > 11) digits = digits.substring(0, 11);
    final text = _MemberFormDialogState._formatPhMobile(digits);
    return TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
  }
}

/// Warning before saving someone new who may already be encoded: lists, per person being added, the
/// existing members they may be (where, birthday, when and by whom encoded). "Go back" is the
/// default; "Save anyway" returns true.
/// Soft warning before adding someone on the Tropa Finder blocklist: each hit shows who is being
/// added, the blocklisted voter, the reason and who blocklisted them, with "View entry".
class _BlocklistedWarningDialog extends StatelessWidget {
  final List<({String adding, Voter voter, VoterFlag flag})> hits;

  const _BlocklistedWarningDialog({required this.hits});

  static final _dateFmt = DateFormat('MMM d, y');

  @override
  Widget build(BuildContext context) {
    final textCol = TropaColors.textHigh(context);
    final subtextCol = TropaColors.textMedium(context);
    final warn = TropaColors.errorOf(context);

    return AlertDialog(
      backgroundColor: TropaColors.cardOf(context),
      title: Row(
        children: [
          Icon(Icons.block, color: warn),
          const SizedBox(width: 8),
          Expanded(child: Text('On the blocklist', style: TropaText.dialogTitle(textCol))),
        ],
      ),
      content: SizedBox(
        width: 560,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              hits.length == 1
                  ? 'This person matches a voter on HOLD in Tropa Finder. Check with an admin before adding them.'
                  : '${hits.length} people you are saving match voters on HOLD in Tropa Finder. Check with an '
                      'admin before adding them.',
              style: TropaText.body(subtextCol),
            ),
            const SizedBox(height: 12),
            Flexible(
              child: SingleChildScrollView(
                child: Container(
                  decoration: BoxDecoration(
                    color: warn.withValues(alpha: 0.04),
                    border: Border.all(color: warn.withValues(alpha: 0.35)),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    children: [
                      for (final (i, h) in hits.indexed) ...[
                        if (i > 0) Divider(height: 1, color: warn.withValues(alpha: 0.2)),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('Adding: ${h.adding}', style: TropaText.meta(subtextCol)),
                                    Text(h.voter.fullName, style: TropaText.bodyStrong(textCol)),
                                    Text(
                                      [h.voter.purok, h.voter.barangay, h.voter.lgu]
                                          .where((x) => (x ?? '').trim().isNotEmpty)
                                          .join(', '),
                                      style: TropaText.meta(subtextCol),
                                    ),
                                    Text('HOLD: ${h.flag.reason ?? 'no reason given'}',
                                        style: TropaText.meta(warn)),
                                    if (h.flag.flaggedBy != null || h.flag.createdAt != null)
                                      Text(
                                        [
                                          if (h.flag.flaggedBy != null) h.flag.flaggedBy!,
                                          if (h.flag.createdAt != null) formatPh(_dateFmt, h.flag.createdAt!),
                                        ].join(' · '),
                                        style: TropaText.caption(subtextCol),
                                      ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              OutlinedButton(
                                style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                                onPressed: () => showBlocklistDetailsDialog(context, h.voter),
                                child: const Text('View entry'),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text('Save anyway', style: TextStyle(color: warn)),
        ),
        ElevatedButton(
          style: TropaStyles.primaryAction(context),
          autofocus: true,
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Go back'),
        ),
      ],
    );
  }
}

class _PossibleDuplicatesDialog extends StatelessWidget {
  /// The people being saved (lastname, firstname, middlename, birth_date), leader first.
  final List<Map<String, dynamic>> people;

  /// Index into [people] -> existing members that may be the same person.
  final Map<int, List<Map<String, dynamic>>> matches;

  const _PossibleDuplicatesDialog({required this.people, required this.matches});

  static String _name(Map<String, dynamic> m) => [
        '${(m['lastname'] ?? '').toString().trim().toUpperCase()},',
        (m['firstname'] ?? '').toString().trim().toUpperCase(),
        (m['middlename'] ?? '').toString().trim().toUpperCase(),
      ].where((s) => s.isNotEmpty).join(' ');

  static String _birth(Map<String, dynamic> m) {
    final b = (m['birth_date'] ?? '').toString();
    return b.length >= 10 ? 'b. ${b.substring(0, 10)}' : 'no birthday';
  }

  @override
  Widget build(BuildContext context) {
    final textCol = TropaColors.textHigh(context);
    final subtextCol = TropaColors.textMedium(context);
    final warn = TropaColors.errorOf(context);
    final count = matches.length;

    return AlertDialog(
      backgroundColor: TropaColors.cardOf(context),
      title: Row(
        children: [
          Icon(Icons.warning_amber_rounded, color: warn),
          const SizedBox(width: 8),
          Expanded(child: Text('Possibly encoded already', style: TropaText.dialogTitle(textCol))),
        ],
      ),
      content: SizedBox(
        width: 560,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              count == 1 && people.length == 1
                  ? 'This person may already be a TROPA member in this barangay. Check before saving.'
                  : '$count of the ${people.length} people you are saving may already be TROPA members in '
                      'this barangay. Check before saving.',
              style: TropaText.body(subtextCol),
            ),
            const SizedBox(height: 12),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final e in matches.entries) ...[
                      Text('Adding: ${_name(people[e.key])} (${_birth(people[e.key])})',
                          style: TropaText.bodyStrong(textCol)),
                      const SizedBox(height: 6),
                      _EncodedMatchList(matches: e.value),
                      const SizedBox(height: 6),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text('Save anyway', style: TextStyle(color: warn)),
        ),
        ElevatedButton(
          style: TropaStyles.primaryAction(context),
          autofocus: true,
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Go back'),
        ),
      ],
    );
  }
}

/// One existing member who may be the person being added, as a row: name on top, then household,
/// birthday, and when and by whom encoded. "View household" opens it; when [onNotSame] is given, a ✕
/// marks it "Not the same person".
class _EncodedMatchRow extends ConsumerWidget {
  final Map<String, dynamic> member;
  final VoidCallback? onNotSame;

  const _EncodedMatchRow({required this.member, this.onNotSame});

  static final _dateFmt = DateFormat('MMM d, y');

  Future<void> _openHousehold(BuildContext context, WidgetRef ref, String id) async {
    final household = await ref.read(supabaseServiceProvider).getHouseholdById(id);
    if (household == null || !context.mounted) return;
    await showTropaDialog<void>(context: context, builder: (_) => HouseholdViewDialog(household: household));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final m = member;
    final textCol = TropaColors.textHigh(context);
    final subtextCol = TropaColors.textMedium(context);
    final householdId = (m['household_id'] ?? '').toString();
    final encodedBy = (m['created_by'] ?? '').toString().trim();
    final encodedOn = parsePh(m['created_date']?.toString());
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_PossibleDuplicatesDialog._name(m), style: TropaText.bodyStrong(textCol)),
                const SizedBox(height: 2),
                Text(
                  [
                    (m['household_name'] ?? 'No household').toString(),
                    _PossibleDuplicatesDialog._birth(m),
                  ].join('  ·  '),
                  style: TropaText.meta(subtextCol),
                ),
                if (encodedOn != null || encodedBy.isNotEmpty)
                  Text(
                    [
                      'Encoded',
                      if (encodedOn != null) formatPh(_dateFmt, encodedOn),
                      if (encodedBy.isNotEmpty) 'by $encodedBy',
                    ].join(' '),
                    style: TropaText.caption(subtextCol),
                  ),
              ],
            ),
          ),
          if (householdId.isNotEmpty) ...[
            const SizedBox(width: 12),
            OutlinedButton(
              style: TropaStyles.secondaryAction(context).copyWith(
                padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
                textStyle: WidgetStatePropertyAll(TropaText.action()),
              ),
              onPressed: () => _openHousehold(context, ref, householdId),
              child: const Text('View household'),
            ),
          ],
          if (onNotSame != null)
            IconButton(
              icon: Icon(Icons.close, size: 18, color: subtextCol),
              tooltip: 'Not the same person',
              onPressed: onNotSame,
            ),
        ],
      ),
    );
  }
}

/// Existing members who may be the person being added, in one bordered box with dividers.
class _EncodedMatchList extends StatelessWidget {
  final List<Map<String, dynamic>> matches;
  final void Function(String id)? onNotSame;
  final Widget? header;

  const _EncodedMatchList({required this.matches, this.onNotSame, this.header});

  @override
  Widget build(BuildContext context) {
    final warn = TropaColors.errorOf(context);
    final rows = [
      for (final m in matches)
        _EncodedMatchRow(
          member: m,
          onNotSame: onNotSame == null ? null : () => onNotSame!((m['id'] ?? '').toString()),
        ),
    ];
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
      decoration: BoxDecoration(
        color: warn.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: warn.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (header != null) header!,
          for (final (i, r) in rows.indexed) ...[
            if (i > 0 || header != null) Divider(height: 1, color: warn.withValues(alpha: 0.15)),
            r,
          ],
        ],
      ),
    );
  }
}

/// Shown under a name in the member form while encoding: this person may already be a TROPA member
/// in the barangay. The encoder can open the household, or dismiss a record as someone else.
class _EncodedMatchesBanner extends StatelessWidget {
  final List<Map<String, dynamic>> matches;
  final void Function(String id) onNotSame;

  const _EncodedMatchesBanner({required this.matches, required this.onNotSame});

  @override
  Widget build(BuildContext context) {
    final warn = TropaColors.errorOf(context);
    final textCol = TropaColors.textHigh(context);
    final subtextCol = TropaColors.textMedium(context);
    final shown = matches.take(3).toList();
    final more = matches.length - shown.length;
    return _EncodedMatchList(
      matches: shown,
      onNotSame: onNotSame,
      header: Padding(
        padding: const EdgeInsets.fromLTRB(0, 6, 8, 8),
        child: Row(
          children: [
            Icon(Icons.error_outline, size: 16, color: warn),
            const SizedBox(width: 8),
            Text(
              matches.length == 1 ? 'Already encoded?' : 'Already encoded? ${matches.length} similar records',
              style: TropaText.bodyStrong(textCol),
            ),
            if (more > 0) ...[
              const SizedBox(width: 8),
              Text('(showing 3)', style: TropaText.caption(subtextCol)),
            ],
          ],
        ),
      ),
    );
  }
}
