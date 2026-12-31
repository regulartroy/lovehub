import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:confetti/confetti.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';

import '../services/event_sanity.dart';
import '../services/memory_photo_average_color.dart';
import '../services/memory_photos.dart';
import '../services/shared_streams.dart';

import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';

import '../repositories/event_repository.dart';
import '../services/dashboard_speech.dart';
import '../services/dashboard_today_intent.dart';
import '../services/shopping_voice.dart';
import '../repositories/task_repository.dart';
import '../widgets/dashboard/shopping_voice_confirm.dart';
import '../services/web_resume.dart';
import '../widgets/dashboard/dashboard_birthday_timeline.dart';
import '../widgets/dashboard/dashboard_calendar_overview.dart';
import '../theme/calendar_colors.dart';
import '../widgets/calendar_split_pill.dart';
import '../widgets/dashboard/dashboard_chrome.dart';
import '../widgets/dashboard/dashboard_day_tiles.dart';
import '../widgets/dashboard/dashboard_controls_overlay.dart';
import '../widgets/dashboard/dashboard_theme.dart';
import '../widgets/dashboard/memory_photo_backdrop.dart';
import '../widgets/dashboard/dashboard_today_answer.dart';
import '../services/member_profile.dart';
import '../widgets/hub_memory_image.dart';
import '../widgets/member_avatar.dart';
import 'dashboard/city_weather_card.dart';
import 'dashboard/dashboard_options_screen.dart';
import 'dashboard/quotes_screen.dart';
import '../models/quote_model.dart';
import '../repositories/quote_repository.dart';
import 'dashboard/dashboard_weather_icons.dart';
import '../services/hub_collection.dart';
import '../kiosk/dashboard_takeover.dart';
import '../kiosk/hive_heating_source.dart';
import '../kiosk/kiosk_route.dart';
import '../kiosk/spotify_hub_session.dart';
import '../kiosk/spotify_kiosk_service.dart';
import 'dashboard/dashboard_home_overlays.dart';

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({
    super.key,
    required this.visibleHubs,
    this.speechRecognizer,
    this.initialSlide = 0,
    this.spotify,
    this.heating,
    this.clock,
  });

  final List<MapEntry<String, dynamic>> visibleHubs;

  /// Carousel slide to open on. Used to come back to the same slide after
  /// an update reload.
  final int initialSlide;

  /// Override for tests. Production uses the browser speech recognizer.
  final DashboardSpeechRecognizer? speechRecognizer;

  /// Overrides for tests. Defaults to the hub's shared live Spotify service.
  final SpotifyKioskService? spotify;

  /// Heating source for the temperature takeover. Null until Hive is wired.
  final DashboardHeatingSource? heating;
  final DateTime Function()? clock;

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

enum _DashboardBoot { loading, ready, empty, error }

class _DashboardScreenState extends State<DashboardScreen> {
  late final PageController _pageController = PageController(
    initialPage: widget.initialSlide < 0 ? 0 : widget.initialSlide,
  );
  final List<StreamSubscription<dynamic>> _subs = [];

  late ConfettiController _confettiController;
  int _birthdaySlideIndex = -1;
  bool _hasBirthdayToday = false;

  List<Map<String, dynamic>> _hubMembers = [];
  HubMemberDirectory? _memberDirectory;
  List<Map<String, dynamic>> _rawEvents = [];
  List<Map<String, dynamic>> _eventsAll = [];

  /// recipeId -> imageUrl for cookbook pictures on the meal strip.
  Map<String, String> _recipeImageUrls = {};
  List<Map<String, dynamic>> _birthdays = [];
  List<QueryDocumentSnapshot> _allTasks = [];
  Map<String, dynamic>? _rotaConfig;

  /// In-memory memory rotation. Download URLs are refreshed here only, never
  /// written back to Firestore.
  final MemoryPhotoDeck _photoDeck = MemoryPhotoDeck();

  /// Streams used inside slide widgets. Slides are rebuilt on every data
  /// event, so they must look streams up here instead of creating them.
  final SharedStreams _streams = SharedStreams();
  final Stream<int> _clockTicks = Stream<int>.periodic(
    const Duration(seconds: 1),
    (i) => i,
  ).asBroadcastStream();

  String _primaryCityName = 'Brighton';
  List<Map<String, dynamic>> _savedCities = [];
  final Map<String, dynamic> _weatherCache = {};
  bool _isLoadingWeather = false;
  String? _weatherError;
  Timer? _weatherUpdateTimer;

  // Custom quotes only; there are no built-in ones. Empty hides the slide.
  String _quoteText = '';
  String _quoteAuthor = '';
  Timer? _quoteTimer;
  List<QuoteModel> _customQuotes = [];

  Timer? _midnightTimer;
  DateTime _currentDay = DateUtils.dateOnly(DateTime.now());

  List<Widget> _slides = [];
  int _weatherSlideIndex = 0;
  Timer? _slideTimer;
  Timer? _controlsHideTimer;
  int _currentPageIndex = 0;
  bool _isPlaying = true;
  bool _showControls = false;
  bool _lookAheadDayDetailOpen = false;
  DashboardVoiceState _voice = const DashboardVoiceState();
  late final DashboardSpeechRecognizer _speech;
  final TextEditingController _voiceQueryController = TextEditingController();
  int _listenToken = 0;
  double _slideDuration = 15.0;
  int _secondsSinceLastSlide = 0;
  DateTime? _resumeAutoPlayAt;
  bool _isAutoAnimating = false;
  int _pausedSeconds = 0;
  double _cachedScreenWidth = 0;

  _DashboardBoot _boot = _DashboardBoot.loading;
  String _bootError = '';

  IconData _birthdayIcon(String seed) {
    const icons = [
      Icons.cake_rounded,
      Icons.celebration_rounded,
      Icons.card_giftcard_rounded,
      Icons.stars_rounded,
      Icons.local_play_rounded,
    ];
    return icons[seed.hashCode.abs() % icons.length];
  }

  @override
  void initState() {
    super.initState();
    _currentPageIndex = widget.initialSlide < 0 ? 0 : widget.initialSlide;
    WebResumeController.instance.dashboardOpened(_currentPageIndex);
    _initHomeControls();
    _speech = widget.speechRecognizer ?? createDashboardSpeechRecognizer();
    _confettiController = ConfettiController(
      duration: const Duration(seconds: 4),
    );
    _memberDirectory = HubMemberDirectory(
      currentUser: FirebaseAuth.instance.currentUser,
      onChanged: (members) {
        if (!mounted) return;
        _hubMembers = members;
        if (_boot == _DashboardBoot.ready) {
          _rebuildSlides(_widthOrDefault);
        }
      },
    );

    if (widget.visibleHubs.isEmpty) {
      _boot = _DashboardBoot.empty;
      _signalResumeReady();
    } else {
      _initData();
    }

    _midnightTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      final now = DateUtils.dateOnly(DateTime.now());
      if (now.isAfter(_currentDay)) {
        _currentDay = now;
        _rebuildSlides(_cachedScreenWidth > 0 ? _cachedScreenWidth : 800);
      }
    });
  }

  /// Lets a post-update splash fade once there is something to look at.
  void _signalResumeReady() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      WebResumeController.instance.markReady();
    });
  }

  DashboardHomeController? _home;
  String? _spotifyHubId;
  bool _spotifyShared = false;
  DashboardHeatingSource? _heatingSource;
  bool _heatingOwned = false;

  void _initHomeControls() {
    SpotifyKioskService? spotify = widget.spotify;
    if (spotify == null && widget.visibleHubs.isNotEmpty) {
      _spotifyHubId = widget.visibleHubs.first.key;
      try {
        spotify = SpotifyHubSessions.acquire(_spotifyHubId!);
        _spotifyShared = true;
      } catch (_) {
        spotify = null;
      }
    }
    DashboardHeatingSource? heating = widget.heating;
    if (heating == null && widget.visibleHubs.isNotEmpty) {
      try {
        heating = HiveHeatingSource(hubId: widget.visibleHubs.first.key);
        _heatingOwned = true;
      } catch (_) {
        heating = null;
      }
    }
    _heatingSource = heating;
    if (spotify == null && heating == null) return;
    if (spotify == null) return;
    _home = DashboardHomeController(
      spotify: spotify,
      heating: heating,
      clock: widget.clock,
    )..addListener(_onHomeChanged);
  }

  void _onHomeChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _openHomeControls() async {
    await Navigator.of(
      context,
    ).pushNamed(kKioskRouteName, arguments: kKioskFromApp);
  }

  @override
  void dispose() {
    _home?.removeListener(_onHomeChanged);
    _home?.dispose();
    if (_spotifyShared && _spotifyHubId != null && _home != null) {
      SpotifyHubSessions.release(_spotifyHubId!, _home!.spotify);
    }
    if (_heatingOwned) _heatingSource?.dispose();
    _streams.dispose();
    WebResumeController.instance.dashboardClosed();
    for (final sub in _subs) {
      sub.cancel();
    }
    _listenToken++;
    _speech.cancel();
    _voiceQueryController.dispose();
    _slideTimer?.cancel();
    _controlsHideTimer?.cancel();
    _quoteTimer?.cancel();
    _midnightTimer?.cancel();
    _weatherUpdateTimer?.cancel();
    _pageController.dispose();
    _confettiController.dispose();
    _memberDirectory?.dispose();
    super.dispose();
  }

  List<Map<String, dynamic>> _projectedBirthdays() {
    final virtualEvents = <Map<String, dynamic>>[];
    final currentYear = DateTime.now().year;
    for (final b in _birthdays) {
      final month = b['month'];
      final day = b['day'];
      if (month is! int || day is! int) continue;
      final year = b['year'] as int?;

      for (int y = currentYear - 1; y <= currentYear + 2; y++) {
        final title = year != null
            ? "${b['name']} (${y - year})"
            : "${b['name']}";
        final date = DateTime(y, month, day);
        virtualEvents.add({
          'id': 'bday_${b['id']}_$y',
          'summary': title,
          'start': Timestamp.fromDate(date),
          'end': Timestamp.fromDate(date),
          'allDay': true,
          'category': 'birthday',
          'assignedTo': 'shared',
          'birthdayName': '${b['name']}',
          if (year != null) 'turning': y - year,
        });
      }
    }
    return virtualEvents;
  }

  bool _eventOverlapsDay(Map<String, dynamic> data, DateTime day) {
    return dashboardEventOverlapsDay(data, day);
  }

  Future<void> _initData() async {
    for (final sub in _subs) {
      sub.cancel();
    }
    _subs.clear();
    _quoteTimer?.cancel();
    _weatherUpdateTimer?.cancel();
    _slideTimer?.cancel();

    final hubId = widget.visibleHubs.first.key;

    try {
      final hubDoc = await FirebaseFirestore.instance
          .collection(kHubsCollection)
          .doc(hubId)
          .get();
      if (!hubDoc.exists) {
        if (!mounted) return;
        setState(() {
          _boot = _DashboardBoot.error;
          _bootError = 'This hub could not be found.';
        });
        _signalResumeReady();
        return;
      }

      _memberDirectory?.watch(hubId);

      if (!mounted) return;
      _boot = _DashboardBoot.ready;
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _boot = _DashboardBoot.error;
        _bootError = 'Could not load your home dashboard.';
      });
      _signalResumeReady();
      return;
    }

    _subs.add(
      FirebaseFirestore.instance
          .collection(kHubsCollection)
          .doc(hubId)
          .collection('birthdays')
          .snapshots()
          .listen((snap) {
            if (!mounted) return;
            _birthdays = snap.docs
                .map((d) => {'id': d.id, ...d.data()})
                .toList();
            _eventsAll = [..._rawEvents, ..._projectedBirthdays()];
            _rebuildSlides(_widthOrDefault);
          }, onError: (_) {}),
    );

    final lookBack = DateTime.now().subtract(const Duration(days: 60));
    _subs.add(
      FirebaseFirestore.instance
          .collection(kHubsCollection)
          .doc(hubId)
          .collection('events')
          .where('start', isGreaterThan: Timestamp.fromDate(lookBack))
          .orderBy('start')
          .snapshots()
          .listen((snap) {
            if (!mounted) return;
            _rawEvents = sanitizeEventMaps(
              snap.docs.map((d) => {'id': d.id, ...d.data()}),
            );
            _eventsAll = [..._rawEvents, ..._projectedBirthdays()];
            _rebuildSlides(_widthOrDefault);
          }, onError: (_) {}),
    );

    _subs.add(
      FirebaseFirestore.instance
          .collection(kHubsCollection)
          .doc(hubId)
          .collection('recipes')
          .snapshots()
          .listen((snap) {
            if (!mounted) return;
            final urls = <String, String>{};
            for (final doc in snap.docs) {
              final url = _nonEmptyImageUrl(doc.data()['imageUrl']);
              if (url != null) urls[doc.id] = url;
            }
            _recipeImageUrls = urls;
            _rebuildSlides(_widthOrDefault);
          }, onError: (_) {}),
    );

    _subs.add(
      FirebaseFirestore.instance
          .collection(kHubsCollection)
          .doc(hubId)
          .collection('items')
          .where('isDone', isEqualTo: false)
          .snapshots()
          .listen((snap) {
            if (!mounted) return;
            _allTasks = snap.docs;
            _rebuildSlides(_widthOrDefault);
          }, onError: (_) {}),
    );

    _subs.add(
      FirebaseFirestore.instance
          .collection(kHubsCollection)
          .doc(hubId)
          .collection('rota_settings')
          .doc('config')
          .snapshots()
          .listen((snap) {
            if (!mounted) return;
            _rotaConfig = snap.data();
            _rebuildSlides(_widthOrDefault);
          }, onError: (_) {}),
    );

    _subs.add(
      FirebaseFirestore.instance
          .collection(kHubsCollection)
          .doc(hubId)
          .collection('quotes')
          .snapshots()
          .listen((snap) {
            if (!mounted) return;
            _customQuotes = snap.docs
                .map((d) => QuoteModel.fromMap(d.data(), id: d.id))
                .where((q) => q.text.isNotEmpty)
                .toList();
            _pickRandomQuote();
          }, onError: (_) {}),
    );

    _subs.add(
      FirebaseFirestore.instance
          .collection(kHubsCollection)
          .doc(hubId)
          .collection('photos')
          .snapshots()
          .listen((snap) {
            if (!mounted) return;
            _photoDeck.setPhotos(
              memoryPhotosFromDocs(
                snap.docs.map((doc) => (id: doc.id, data: doc.data())),
              ),
            );
            _rebuildSlides(_widthOrDefault);
          }, onError: (_) {}),
    );

    _initWeatherSystem();
    _startTimer();
    _quoteTimer = Timer.periodic(const Duration(minutes: 2), (_) {
      if (!mounted) return;
      // Advance before the rebuild so this frame shows the new memory.
      commitMemoryRotation(
        advance: _photoDeck.advance,
        evict: evictHubMemoryImage,
        rebuild: _pickRandomQuote,
      );
    });
    _weatherUpdateTimer = Timer.periodic(
      const Duration(hours: 1),
      (_) => _fetchAllWeather(),
    );
    _rebuildSlides(_widthOrDefault);
  }

  double get _widthOrDefault =>
      _cachedScreenWidth > 0 ? _cachedScreenWidth : 800;

  void _pickRandomQuote() {
    if (!mounted) return;
    final pick = pickDashboardQuote(_customQuotes, Random());
    _quoteText = pick?.text ?? '';
    _quoteAuthor = pick?.author ?? '';
    _rebuildSlides(_widthOrDefault);
  }

  void _onMemoryPhotoError(String url) {
    unawaited(
      recoverMemoryPhoto(
        deck: _photoDeck,
        failedUrl: url,
        refreshDownloadUrl: _refreshMemoryDownloadUrl,
        evict: evictHubMemoryImage,
        onChanged: () {
          if (!mounted) return;
          _rebuildSlides(_widthOrDefault);
        },
      ),
    );
  }

  /// One metadata read for a hub photo object. The image bytes still come
  /// from the download URL itself.
  Future<String?> _refreshMemoryDownloadUrl(String storagePath) async {
    try {
      return await FirebaseStorage.instance.ref(storagePath).getDownloadURL();
    } catch (_) {
      debugPrint('Memory photo URL refresh failed');
      return null;
    }
  }

  HubMemberPalette get _memberPalette =>
      HubMemberPalette.fromMembers(_hubMembers);

  Widget _memberAvatar(String uid, {double radius = 14}) {
    final who = _memberPalette.whoColor(uid);
    if (uid == 'shared') {
      return MemberAvatar(
        radius: radius,
        backgroundColor: DashboardTheme.fade(who, 0.28),
        foregroundColor: who,
        icon: Icons.favorite_rounded,
      );
    }

    Map<String, dynamic>? member;
    for (final candidate in _hubMembers) {
      final candidateUid = candidate['uid']?.toString() ?? '';
      if (candidateUid.isEmpty) continue;
      if (candidateUid == uid || _memberPalette.samePerson(uid, candidateUid)) {
        member = candidate;
        break;
      }
    }
    final fallback = switch (uid.trim().toLowerCase()) {
      'tom' => 'Tom',
      'maria' => 'Maria',
      _ => null,
    };
    return MemberAvatar(
      photoURL: member?['photoURL']?.toString(),
      name: member?['name']?.toString() ?? fallback,
      radius: radius,
      backgroundColor: who,
    );
  }

  Future<void> _initWeatherSystem() async {
    var uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null && _hubMembers.isNotEmpty) uid = _hubMembers.first['uid'];
    if (uid == null) return;

    _subs.add(
      FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .snapshots()
          .listen((snapshot) {
            if (!mounted) return;
            final data = snapshot.data();
            final rawCities = data?['weatherCities'] ?? [];
            _savedCities = (rawCities as List).isEmpty
                ? [
                    {'name': 'Brighton', 'lat': 50.82, 'lng': -0.13},
                  ]
                : List<Map<String, dynamic>>.from(rawCities);
            _primaryCityName =
                data?['primaryCity'] ?? _savedCities.first['name'];
            if (data != null && data.containsKey('dashboardSlideDuration')) {
              _slideDuration = (data['dashboardSlideDuration'] as num)
                  .toDouble();
            }
            _fetchAllWeather();
          }, onError: (_) {}),
    );
  }

  Future<void> _fetchAllWeather() async {
    if (_savedCities.isEmpty) return;
    if (mounted) {
      setState(() {
        _isLoadingWeather = true;
        _weatherError = null;
      });
    }
    try {
      for (final city in _savedCities) {
        final url = Uri.parse(
          'https://api.open-meteo.com/v1/forecast?latitude=${city['lat']}&longitude=${city['lng']}&current=temperature_2m,weather_code,is_day&hourly=temperature_2m,weather_code,precipitation_probability,is_day&daily=weather_code,temperature_2m_max,temperature_2m_min&timezone=auto&forecast_days=7',
        );
        final response = await http.get(url);
        if (response.statusCode == 200 && mounted) {
          _weatherCache[city['name']] = json.decode(response.body);
        }
      }
    } catch (e) {
      _weatherError = 'Forecast is taking a pause.';
      debugPrint('Weather fetch error: $e');
    } finally {
      if (mounted) {
        setState(() => _isLoadingWeather = false);
        _rebuildSlides(_widthOrDefault);
      }
    }
  }

  Future<void> _setPrimaryCity(String cityName) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;
    await FirebaseFirestore.instance.collection('users').doc(uid).set({
      'primaryCity': cityName,
    }, SetOptions(merge: true));
    if (!mounted) return;
    _primaryCityName = cityName;
    _rebuildSlides(_widthOrDefault);
  }

  Future<void> _deleteCity(String cityName) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;
    final newCities = List<Map<String, dynamic>>.from(_savedCities)
      ..removeWhere((c) => c['name'] == cityName);
    if (_primaryCityName == cityName && newCities.isNotEmpty) {
      _setPrimaryCity(newCities.first['name']);
    }
    await FirebaseFirestore.instance.collection('users').doc(uid).set({
      'weatherCities': newCities,
    }, SetOptions(merge: true));
  }

  void _showCitySearchDialog() {
    final searchCtrl = TextEditingController();
    var searchResults = <dynamic>[];
    var isSearching = false;
    String? searchError;

    showDialog(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          backgroundColor: DashboardTheme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DashboardTheme.radiusLg),
          ),
          title: const Text('Add city', style: TextStyle(color: Colors.white)),
          content: SizedBox(
            width: double.maxFinite,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: searchCtrl,
                  style: const TextStyle(color: Colors.white),
                  onSubmitted: (_) => _runCitySearch(
                    searchCtrl.text,
                    (fn) => setDialogState(() {
                      fn();
                    }),
                    (results, error, loading) {
                      searchResults = results;
                      searchError = error;
                      isSearching = loading;
                    },
                    () => isSearching,
                  ),
                  decoration: InputDecoration(
                    hintText: 'Search (e.g. Manchester)',
                    hintStyle: TextStyle(color: Colors.grey.shade600),
                    filled: true,
                    fillColor: Colors.white10,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                    suffixIcon: IconButton(
                      icon: const Icon(Icons.search, color: Colors.white),
                      onPressed: () => _runCitySearch(
                        searchCtrl.text,
                        (fn) => setDialogState(() {
                          fn();
                        }),
                        (results, error, loading) {
                          searchResults = results;
                          searchError = error;
                          isSearching = loading;
                        },
                        () => isSearching,
                      ),
                    ),
                  ),
                ),
                if (isSearching)
                  const Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: LinearProgressIndicator(
                      color: DashboardTheme.weather,
                    ),
                  ),
                if (searchError != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      searchError!,
                      style: const TextStyle(color: DashboardTheme.inkMuted),
                    ),
                  ),
                if (searchResults.isNotEmpty)
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 200),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: searchResults.length,
                      itemBuilder: (context, index) {
                        final city = searchResults[index];
                        return ListTile(
                          leading: const Icon(
                            Icons.place,
                            color: DashboardTheme.weather,
                          ),
                          title: Text(
                            '${city['name']}, ${city['country'] ?? ''}',
                            style: const TextStyle(color: Colors.white),
                          ),
                          onTap: () async {
                            final uid = FirebaseAuth.instance.currentUser?.uid;
                            if (uid != null) {
                              final newCities = List<Map<String, dynamic>>.from(
                                _savedCities,
                              );
                              if (!newCities.any(
                                (c) => c['name'] == city['name'],
                              )) {
                                newCities.add({
                                  'name': city['name'],
                                  'lat': city['latitude'],
                                  'lng': city['longitude'],
                                });
                                await FirebaseFirestore.instance
                                    .collection('users')
                                    .doc(uid)
                                    .set({
                                      'weatherCities': newCities,
                                    }, SetOptions(merge: true));
                              }
                            }
                            if (context.mounted) Navigator.pop(context);
                          },
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text(
                'Cancel',
                style: TextStyle(color: Colors.white54),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _runCitySearch(
    String query,
    void Function(VoidCallback fn) setDialogState,
    void Function(List<dynamic> results, String? error, bool loading) apply,
    bool Function() isSearching,
  ) async {
    if (query.trim().isEmpty || isSearching()) return;
    setDialogState(() => apply(const [], null, true));
    try {
      final res = await http.get(
        Uri.parse(
          'https://geocoding-api.open-meteo.com/v1/search?name=${Uri.encodeQueryComponent(query.trim())}&count=5&language=en&format=json',
        ),
      );
      final results =
          (json.decode(res.body)['results'] as List<dynamic>?) ?? [];
      setDialogState(
        () => apply(
          results,
          results.isEmpty
              ? 'No matching cities. Try a different spelling.'
              : null,
          false,
        ),
      );
    } catch (_) {
      setDialogState(
        () => apply(const [], 'Could not search right now. Try again.', false),
      );
    }
  }

  int? _primaryWeatherCode() {
    final data = _weatherCache[_primaryCityName];
    if (data == null) return null;
    return (data['current']?['weather_code'] as num?)?.toInt();
  }

  String _formatMultiDayTitle(Map<String, dynamic> data, DateTime currentDate) {
    final title = (data['summary'] ?? 'Event').toString();
    final start = dashboardEventDateTime(data['start']);
    if (start == null) return title;
    var end = dashboardEventDateTime(data['end']) ?? start;
    if (end.isBefore(start)) end = start;
    if (!DateUtils.isSameDay(start, end)) {
      final totalDays =
          DateUtils.dateOnly(end).difference(DateUtils.dateOnly(start)).inDays +
          1;
      if (totalDays < 2) return title;
      final currentDayNum =
          (DateUtils.dateOnly(
                    currentDate,
                  ).difference(DateUtils.dateOnly(start)).inDays +
                  1)
              .clamp(1, totalDays);
      return '$title (Day $currentDayNum/$totalDays)';
    }
    return title;
  }

  DashboardMetrics _metricsFor(double width) =>
      DashboardMetrics(Size(width, 800));

  /// Builds one slide; a slide that throws is logged and left out, so one
  /// bad record can never blank the whole dashboard.
  void _addSlide(List<Widget> slides, String name, Widget Function() build) {
    final slide = guardedBuild('slide $name', build);
    if (slide != null) slides.add(slide);
  }

  List<Widget> _generateSlides(double screenWidth) {
    final slides = <Widget>[];
    final metrics = _metricsFor(screenWidth);

    _addSlide(slides, 'schedule', () => _buildScheduleSlide(metrics));
    _addSlide(
      slides,
      'look ahead',
      () => DashboardCalendarOverviewSlide(
        key: const ValueKey('look-ahead-slide'),
        metrics: metrics,
        events: _eventsAll,
        now: DateTime.now(),
        members: _hubMembers,
        onDayTap: _onLookAheadDayTap,
        onCloseDayDetail: _onLookAheadDayDetailClosed,
        onConfirmTentative: _confirmTentativeEvent,
        onMarkTentative: _markEventTentative,
        showHeader: false,
      ),
    );

    final nonShopTasks = _allTasks.where((t) {
      final d = t.data() as Map<String, dynamic>;
      return d['listName'] != 'Shopping' && d['status'] != 'pending_acceptance';
    }).toList();
    if (nonShopTasks.isNotEmpty) {
      _addSlide(slides, 'tasks', () => _buildTasksSlide(nonShopTasks, metrics));
    }

    if (_rotaConfig != null && !_rotaConfig!.containsKey('cycleLength')) {
      _addSlide(slides, 'chores', () => _buildWeeklyChoresSlide(metrics));
    }

    final shopItems = _allTasks
        .where((t) => (t.data() as Map)['listName'] == 'Shopping')
        .toList();
    final urgentShop = shopItems
        .where((t) => (t.data() as Map)['isUrgent'] == true)
        .toList();
    final regularShop = shopItems
        .where((t) => (t.data() as Map)['isUrgent'] != true)
        .toList();

    if (metrics.isCompact) {
      if (urgentShop.isNotEmpty) {
        _addSlide(
          slides,
          'shopping',
          () => _buildShoppingSlide(
            urgentShop,
            regular: const [],
            metrics: metrics,
            mobileUrgent: true,
          ),
        );
      }
      if (regularShop.isNotEmpty) {
        _addSlide(
          slides,
          'shopping',
          () => _buildShoppingSlide(
            const [],
            regular: regularShop,
            metrics: metrics,
            mobileUrgent: false,
          ),
        );
      }
    } else if (shopItems.isNotEmpty) {
      _addSlide(
        slides,
        'shopping',
        () => _buildShoppingSlide(
          urgentShop,
          regular: regularShop,
          metrics: metrics,
        ),
      );
    }

    final today = DateUtils.dateOnly(DateTime.now());
    final birthdays =
        _eventsAll.where((d) {
          if ((d['category'] ?? '') != 'birthday') return false;
          final start = (d['start'] as Timestamp).toDate();
          return start.isAfter(
                DateTime.now().subtract(const Duration(days: 1)),
              ) &&
              start.isBefore(DateTime.now().add(const Duration(days: 365)));
        }).toList()..sort(
          (a, b) =>
              (a['start'] as Timestamp).compareTo(b['start'] as Timestamp),
        );
    final topBirthdays = birthdays.take(10).toList();
    _hasBirthdayToday = topBirthdays.any((d) {
      final start = (d['start'] as Timestamp).toDate();
      return DateUtils.dateOnly(start).difference(today).inDays == 0;
    });

    var showBirthdays = false;
    if (topBirthdays.isNotEmpty) {
      final next = (topBirthdays.first['start'] as Timestamp).toDate();
      if (DateUtils.dateOnly(next).difference(today).inDays <= 21) {
        showBirthdays = true;
      }
    }
    if (showBirthdays) {
      _birthdaySlideIndex = slides.length;
      _addSlide(slides, 'birthdays', () => _buildBirthdaysSlide(metrics));
    } else {
      _birthdaySlideIndex = -1;
    }

    if (_quoteText.isNotEmpty) {
      _addSlide(slides, 'affirmations', () => _buildAffirmationsSlide(metrics));
    }
    _weatherSlideIndex = slides.length;
    _addSlide(slides, 'weather', () => _buildWeatherSlide(metrics));

    if (_photoDeck.hasPhotos) {
      _addSlide(slides, 'photos', () => _buildPhotosSlide(metrics));
    }

    return slides;
  }

  Widget _buildScheduleSlide(DashboardMetrics metrics) {
    return DashboardSlide(
      metrics: metrics,
      tint: DashboardTheme.schedule,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: metrics.isCompact
                ? _buildScheduleBox(
                    metrics,
                    startDayOffset: 0,
                    dayCount: 7,
                    large: false,
                  )
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        flex: 64,
                        child: _buildScheduleBox(
                          metrics,
                          startDayOffset: 0,
                          dayCount: 2,
                          large: true,
                        ),
                      ),
                      SizedBox(width: metrics.isWide ? 32 : 24),
                      Expanded(
                        flex: 36,
                        child: _buildScheduleBox(
                          metrics,
                          startDayOffset: 2,
                          dayCount: 5,
                          large: false,
                        ),
                      ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildScheduleBox(
    DashboardMetrics metrics, {
    required int startDayOffset,
    required int dayCount,
    required bool large,
  }) {
    final todayStart = DateUtils.dateOnly(DateTime.now());
    return DashboardGlassCard(
      tint: DashboardTheme.schedule,
      padding: EdgeInsets.all(large ? 28 : 20),
      child: ListView(
        children: List.generate(dayCount, (index) {
          final i = startDayOffset + index;
          final checkDate = calendarDayOffset(todayStart, i);
          final events =
              _eventsAll.where((d) {
                return guardedBuild('schedule filter ${d['id']}', () {
                      if (!_eventOverlapsDay(d, checkDate)) return false;
                      if (i == 0 && d['allDay'] != true) {
                        final start = (d['start'] as Timestamp).toDate();
                        final end = d['end'] != null
                            ? (d['end'] as Timestamp).toDate()
                            : start;
                        if (end.isBefore(DateTime.now())) return false;
                      }
                      return true;
                    }) ??
                    false;
              }).toList()..sort(
                (a, b) => (a['start'] as Timestamp).compareTo(
                  b['start'] as Timestamp,
                ),
              );

          var emptyText = 'Nothing planned';
          if (events.isEmpty && i == 0) {
            final hadAny = _eventsAll.any(
              (d) => _eventOverlapsDay(d, checkDate),
            );
            if (hadAny) emptyText = 'All done for today';
          }

          final label = i == 0
              ? 'TODAY'
              : i == 1
              ? 'TOMORROW'
              : DateFormat('EEE d MMM').format(checkDate).toUpperCase();

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: EdgeInsets.only(
                  top: index == 0 ? 0 : (large ? 24 : 18),
                  bottom: 10,
                ),
                child: Row(
                  children: [
                    Text(
                      label,
                      style: TextStyle(
                        color: i == 0
                            ? Colors.greenAccent
                            : const Color(0xFF8FB0C8),
                        fontSize: large ? 22 : 18,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.3,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Divider(
                        color: DashboardTheme.fade(
                          i == 0 ? Colors.greenAccent : Colors.white,
                          0.2,
                        ),
                        height: 1,
                      ),
                    ),
                  ],
                ),
              ),
              if (events.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(left: 4, bottom: 8),
                  child: Text(
                    emptyText,
                    style: TextStyle(
                      color: DashboardTheme.inkFaint,
                      fontSize: large ? 20 : 17,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                )
              else if (large)
                DashboardDayTiles(
                  items: [for (final d in events) _dayItem(d, checkDate)],
                )
              else
                ...events.map((d) => _eventRow(d, checkDate, large)),
            ],
          );
        }),
      ),
    );
  }

  DashboardDayItem _dayItem(Map<String, dynamic> data, DateTime checkDate) {
    final category = data['category'] ?? 'general';
    final isMeal = category == 'meal';
    final dayStart = DateUtils.dateOnly(checkDate);
    final nextDay = calendarDayOffset(dayStart, 1);
    final start = dashboardEventDateTime(data['start']);
    final end = dashboardEventDateTime(data['end']);
    final coversDay =
        start != null &&
        end != null &&
        !start.isAfter(dayStart) &&
        !end.isBefore(nextDay);
    return DashboardDayItem(
      style: CalendarColors.fromMap(data, palette: _memberPalette),
      title: _formatMultiDayTitle(data, checkDate),
      timeLabel: isMeal ? '' : dashboardEventTimeRangeLabel(data),
      start: start == null || start.isBefore(dayStart) ? dayStart : start,
      allDay: !isMeal && (data['allDay'] == true || coversDay),
      birthday: category == 'birthday',
      meal: isMeal,
      mealLabel: isMeal ? dashboardMealLabel(checkDate) : null,
      imageUrl: isMeal ? _recipeImageUrl(data) : null,
      avatar: isMeal
          ? null
          : _memberAvatar(data['assignedTo'] ?? 'shared', radius: 13),
      icon: isMeal ? Icons.restaurant_menu : null,
    );
  }

  String? _recipeImageUrl(Map<String, dynamic> data) {
    final id = data['recipeId'];
    if (id is! String || id.trim().isEmpty) return null;
    return _recipeImageUrls[id.trim()];
  }

  static String? _nonEmptyImageUrl(dynamic value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : null;

  Widget _eventRow(Map<String, dynamic> data, DateTime checkDate, bool large) {
    final isMeal = data['category'] == 'meal';
    final category = data['category'] ?? 'general';
    final ownerId = data['assignedTo'] ?? 'shared';
    final timeStr = dashboardEventTimeRangeLabel(data);

    final style = CalendarColors.fromMap(data, palette: _memberPalette);

    return CalendarSplitPill(
      style: style,
      title: _formatMultiDayTitle(data, checkDate),
      subtitle: isMeal ? null : timeStr,
      fitSubtitle: true,
      tentativeMarkInline: true,
      density: large
          ? CalendarSplitPillDensity.comfortable
          : CalendarSplitPillDensity.regular,
      margin: const EdgeInsets.only(bottom: 12),
      leading: _memberAvatar(ownerId, radius: large ? 16 : 13),
      trailing: category == 'birthday'
          ? Icon(
              _birthdayIcon(data['id'] ?? data['summary']),
              size: large ? 20 : 16,
            )
          : isMeal
          ? Icon(Icons.restaurant, size: large ? 20 : 16)
          : null,
    );
  }

  Widget _buildSmartMasonry({
    required DashboardMetrics metrics,
    required List<Map<String, dynamic>> groups,
  }) {
    if (groups.isEmpty) return const SizedBox.shrink();

    if (metrics.isCompact) {
      return ListView(
        children: groups
            .map(
              (g) => Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: g['widget'] as Widget,
              ),
            )
            .toList(),
      );
    }

    groups.sort((a, b) => (b['count'] as int).compareTo(a['count'] as int));
    final columnCount = metrics.isWide && groups.length >= 3 ? 3 : 2;
    final columns = List.generate(columnCount, (_) => <Widget>[]);
    for (var i = 0; i < groups.length; i++) {
      columns[i % columnCount].add(
        Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: groups[i]['widget'] as Widget,
        ),
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < columns.length; i++) ...[
          if (i > 0) const SizedBox(width: 20),
          Expanded(child: ListView(children: columns[i])),
        ],
      ],
    );
  }

  Widget _buildUserGroupBox({
    required String ownerId,
    required List<dynamic> items,
    required Color themeColor,
    required bool isTasks,
    required DashboardMetrics metrics,
    List<String>? completedChores,
  }) {
    if (items.isEmpty) return const SizedBox.shrink();

    var title = 'SHARED';
    if (ownerId != 'shared') {
      final member = _hubMembers.firstWhere(
        (m) => m['uid'] == ownerId,
        orElse: () => {'name': 'Partner'},
      );
      title = member['name'].toString().toUpperCase();
    }

    return DashboardGlassCard(
      tint: themeColor,
      padding: EdgeInsets.all(metrics.isCompact ? 18 : 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _memberAvatar(ownerId, radius: metrics.isCompact ? 18 : 22),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: themeColor,
                    fontSize: metrics.isCompact ? 18 : 22,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.1,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          ...items.map((item) {
            if (isTasks) {
              final d =
                  (item as QueryDocumentSnapshot).data()
                      as Map<String, dynamic>;
              final isUrgent = d['isUrgent'] == true;
              return Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      isUrgent ? Icons.error_rounded : Icons.circle_outlined,
                      color: isUrgent ? Colors.redAccent : Colors.white38,
                      size: metrics.isCompact ? 22 : 26,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        d['text'] ?? '',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: metrics.bodySize,
                          fontWeight: isUrgent
                              ? FontWeight.w700
                              : FontWeight.w400,
                          height: 1.25,
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }

            final chore = item as Map<String, dynamic>;
            final isDone = completedChores?.contains(chore['id']) ?? false;
            return Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  DashboardChoreIcon(
                    title: (chore['title'] ?? '').toString(),
                    done: isDone,
                    tint: themeColor,
                    size: metrics.isCompact ? 30 : 36,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      chore['title'] ?? '',
                      style: TextStyle(
                        color: isDone ? Colors.white38 : Colors.white,
                        fontSize: metrics.bodySize,
                        decoration: isDone ? TextDecoration.lineThrough : null,
                        height: 1.25,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${chore['effortMinutes']}m',
                    style: TextStyle(
                      color: isDone ? Colors.white24 : themeColor,
                      fontSize: metrics.isCompact ? 16 : 20,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            );
          }),
        ],
      ),
    );
  }

  Widget _buildTasksSlide(
    List<QueryDocumentSnapshot> tasks,
    DashboardMetrics metrics,
  ) {
    final grouped = <String, List<QueryDocumentSnapshot>>{'shared': []};
    for (final member in _hubMembers) {
      grouped[member['uid']] = [];
    }
    for (final task in tasks) {
      final owner =
          (task.data() as Map<String, dynamic>)['assignedTo'] ?? 'shared';
      grouped.putIfAbsent(owner, () => []).add(task);
    }

    final layoutGroups = <Map<String, dynamic>>[];
    grouped.forEach((ownerId, items) {
      if (items.isEmpty) return;
      items.sort((a, b) {
        final aUrgent = (a.data() as Map)['isUrgent'] == true;
        final bUrgent = (b.data() as Map)['isUrgent'] == true;
        if (aUrgent && !bUrgent) return -1;
        if (!aUrgent && bUrgent) return 1;
        return 0;
      });
      layoutGroups.add({
        'id': ownerId,
        'count': items.length,
        'widget': _buildUserGroupBox(
          ownerId: ownerId,
          items: items,
          themeColor: DashboardTheme.tasks,
          isTasks: true,
          metrics: metrics,
        ),
      });
    });

    return DashboardSlide(
      metrics: metrics,
      tint: DashboardTheme.tasks,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DashboardSectionHeader(
            metrics: metrics,
            icon: Icons.task_alt_rounded,
            tint: DashboardTheme.tasks,
            title: 'TASKS',
          ),
          const SizedBox(height: 18),
          Expanded(
            child: _buildSmartMasonry(metrics: metrics, groups: layoutGroups),
          ),
        ],
      ),
    );
  }

  Widget _rotaEmptySlide(DashboardMetrics metrics, String message) {
    return DashboardSlide(
      metrics: metrics,
      tint: DashboardTheme.rota,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DashboardSectionHeader(
            metrics: metrics,
            icon: Icons.cleaning_services_rounded,
            tint: DashboardTheme.rota,
            title: 'HOUSE ROTA',
          ),
          Expanded(
            child: DashboardEmptyState(
              icon: Icons.cleaning_services_outlined,
              tint: DashboardTheme.rota,
              title: 'A quiet week',
              message: message,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWeeklyChoresSlide(DashboardMetrics metrics) {
    if (_rotaConfig == null || _rotaConfig!['anchorDate'] == null) {
      return _rotaEmptySlide(
        metrics,
        'The rota is not set up yet. Add chores from the Rota tab.',
      );
    }

    final anchorDate = (_rotaConfig!['anchorDate'] as Timestamp).toDate();
    final daysSince = DateUtils.dateOnly(
      DateTime.now(),
    ).difference(DateUtils.dateOnly(anchorDate)).inDays;
    if (daysSince < 0) {
      return _rotaEmptySlide(metrics, 'This week’s rota has not started yet.');
    }

    final absoluteWeekNum = (daysSince ~/ 7) + 1;
    final currentCycleWeek = ((daysSince ~/ 7) % 8) + 1;
    final startOfWeek = DateUtils.dateOnly(
      anchorDate,
    ).add(Duration(days: (absoluteWeekNum - 1) * 7));
    final weekId = DateFormat('yyyy-MM-dd').format(startOfWeek);
    final blueprint = _rotaConfig!['blueprint'] as Map<String, dynamic>? ?? {};
    final weekChores = List<Map<String, dynamic>>.from(
      blueprint[currentCycleWeek.toString()] ?? [],
    );
    if (weekChores.isEmpty) {
      return _rotaEmptySlide(
        metrics,
        'No chores on the rota this week. Enjoy the calm.',
      );
    }

    final hubId = widget.visibleHubs.first.key;
    final logKey = 'log:$hubId:week_$weekId';
    _streams.evictPrefix('log:$hubId:', keep: logKey);
    return StreamBuilder<DocumentSnapshot>(
      stream: _streams.watch(
        logKey,
        () => FirebaseFirestore.instance
            .collection(kHubsCollection)
            .doc(hubId)
            .collection('rota_logs')
            .doc('week_$weekId')
            .snapshots(),
      ),
      builder: (context, snapshot) {
        var completed = <String>[];
        if (snapshot.hasData && snapshot.data!.exists) {
          completed = List<String>.from(
            (snapshot.data!.data() as Map<String, dynamic>)['completed'] ?? [],
          );
        }
        final progress = completed.length / weekChores.length;

        final grouped = <String, List<Map<String, dynamic>>>{'shared': []};
        for (final member in _hubMembers) {
          grouped[member['uid']] = [];
        }
        for (final chore in weekChores) {
          final owner = chore['assignedTo'] ?? 'shared';
          grouped.putIfAbsent(owner, () => []).add(chore);
        }

        final layoutGroups = <Map<String, dynamic>>[];
        grouped.forEach((ownerId, items) {
          if (items.isEmpty) return;
          items.sort((a, b) {
            final aDone = completed.contains(a['id']);
            final bDone = completed.contains(b['id']);
            if (aDone && !bDone) return 1;
            if (!aDone && bDone) return -1;
            return 0;
          });
          layoutGroups.add({
            'id': ownerId,
            'count': items.length,
            'widget': _buildUserGroupBox(
              ownerId: ownerId,
              items: items,
              themeColor: DashboardTheme.rota,
              isTasks: false,
              completedChores: completed,
              metrics: metrics,
            ),
          });
        });

        return DashboardSlide(
          metrics: metrics,
          tint: DashboardTheme.rota,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DashboardSectionHeader(
                metrics: metrics,
                icon: Icons.cleaning_services_rounded,
                tint: DashboardTheme.rota,
                title: 'HOUSE ROTA',
                trailing: SizedBox(
                  width: metrics.isCompact ? 48 : 56,
                  height: metrics.isCompact ? 48 : 56,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      CircularProgressIndicator(
                        value: progress,
                        color: DashboardTheme.rota,
                        backgroundColor: Colors.white10,
                        strokeWidth: 7,
                      ),
                      Center(
                        child: Text(
                          '${(progress * 100).toInt()}%',
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                            fontSize: metrics.isCompact ? 11 : 13,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 18),
              Expanded(
                child: _buildSmartMasonry(
                  metrics: metrics,
                  groups: layoutGroups,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildShoppingSlide(
    List<QueryDocumentSnapshot> urgent, {
    required List<QueryDocumentSnapshot> regular,
    required DashboardMetrics metrics,
    bool? mobileUrgent,
  }) {
    final isMobileUrgent = mobileUrgent == true;
    final isMobileRegular = mobileUrgent == false;
    final title = isMobileUrgent
        ? 'PRIORITY SHOPPING'
        : (isMobileRegular ? 'SHOPPING' : 'SHOPPING');

    return DashboardSlide(
      metrics: metrics,
      tint: DashboardTheme.shopping,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DashboardSectionHeader(
            metrics: metrics,
            icon: Icons.shopping_cart_rounded,
            tint: DashboardTheme.shopping,
            title: title,
          ),
          const SizedBox(height: 18),
          Expanded(
            child: metrics.isCompact
                ? DashboardGlassCard(
                    tint: isMobileUrgent
                        ? DashboardTheme.shoppingUrgent
                        : DashboardTheme.shopping,
                    child: _shopList(
                      isMobileUrgent ? urgent : regular,
                      isUrgent: isMobileUrgent,
                      metrics: metrics,
                    ),
                  )
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (urgent.isNotEmpty)
                        Expanded(
                          child: _shopColumn(
                            'PRIORITY',
                            urgent,
                            urgent: true,
                            metrics: metrics,
                          ),
                        ),
                      if (urgent.isNotEmpty && regular.isNotEmpty)
                        const SizedBox(width: 20),
                      if (regular.isNotEmpty)
                        Expanded(
                          child: _shopColumn(
                            'REGULAR',
                            regular,
                            urgent: false,
                            metrics: metrics,
                          ),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _shopColumn(
    String title,
    List<QueryDocumentSnapshot> items, {
    required bool urgent,
    required DashboardMetrics metrics,
  }) {
    return DashboardGlassCard(
      tint: urgent ? DashboardTheme.shoppingUrgent : DashboardTheme.shopping,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (urgent) ...[
            Text(
              title,
              style: const TextStyle(
                color: DashboardTheme.shoppingUrgent,
                fontSize: 16,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.3,
              ),
            ),
            const SizedBox(height: 12),
          ],
          Expanded(
            child: _shopList(items, isUrgent: urgent, metrics: metrics),
          ),
        ],
      ),
    );
  }

  Widget _shopList(
    List<QueryDocumentSnapshot> items, {
    required bool isUrgent,
    required DashboardMetrics metrics,
  }) {
    if (items.isEmpty) {
      return const DashboardEmptyState(
        icon: Icons.shopping_basket_outlined,
        tint: DashboardTheme.shopping,
        title: 'List is clear',
        message: 'Nothing waiting on this shopping list.',
      );
    }
    return ListView(
      children: items.map((t) {
        final data = t.data() as Map<String, dynamic>;
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: [
              Icon(
                isUrgent ? Icons.error_rounded : Icons.circle_outlined,
                color: isUrgent ? Colors.redAccent : Colors.white38,
                size: metrics.isCompact ? 22 : 26,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Text(
                  data['text'] ?? '',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: metrics.isCompact ? 20 : 26,
                    height: 1.25,
                  ),
                ),
              ),
            ],
          ),
        );
      }).toList(),
    );
  }

  Widget _buildBirthdaysSlide(DashboardMetrics metrics) {
    final now = DateTime.now();
    return DashboardBirthdaysSlide(
      key: const ValueKey('birthdays-slide'),
      metrics: metrics,
      today: now,
      birthdays: dashboardBirthdaysInLookAhead(
        _eventsAll,
        now: now,
        members: _hubMembers,
      ),
    );
  }

  /// Opens the Quotes page. [pause] stops the slideshow while it is open
  /// (not needed from the options screen, which already paused it).
  Future<void> _openQuotes(
    BuildContext navContext, {
    bool pause = false,
  }) async {
    if (pause) {
      setState(() => _isPlaying = false);
    }
    await Navigator.push(
      navContext,
      MaterialPageRoute(
        builder: (_) => QuotesScreen(
          hubId: widget.visibleHubs.first.key,
          repository: FirestoreQuoteRepository(),
          speechRecognizer: _speech,
        ),
      ),
    );
    if (pause && mounted) {
      setState(() {
        _isPlaying = true;
        _secondsSinceLastSlide = 0;
        _resumeAutoPlayAt = null;
      });
    }
  }

  Widget _buildAffirmationsSlide(DashboardMetrics metrics) {
    return DashboardSlide(
      metrics: metrics,
      tint: DashboardTheme.accent,
      padding: EdgeInsets.symmetric(
        horizontal: metrics.isCompact ? 28 : 72,
        vertical: metrics.slidePadTop,
      ),
      child: Stack(
        children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 920),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    Icons.favorite_rounded,
                    color: DashboardTheme.accent,
                    size: metrics.isCompact ? 40 : 56,
                  ),
                  const SizedBox(height: 24),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: metrics.size.width),
                      child: Text(
                        '"$_quoteText"',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: metrics.quoteSize,
                          fontWeight: FontWeight.w300,
                          letterSpacing: 0.4,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ),
                  if (_quoteAuthor.isNotEmpty) ...[
                    const SizedBox(height: 22),
                    Text(
                      '— $_quoteAuthor',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: DashboardTheme.fade(DashboardTheme.accent, 0.85),
                        fontSize: metrics.isCompact ? 16 : 20,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 1.4,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          Positioned(
            bottom: 0,
            right: 0,
            child: IconButton(
              icon: const Icon(
                Icons.add_comment_rounded,
                color: Colors.white24,
                size: 32,
              ),
              onPressed: () => _openQuotes(context, pause: true),
              tooltip: 'Quotes',
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWeatherSlide(DashboardMetrics metrics) {
    final cards = _savedCities
        .map((city) {
          final name = city['name'] as String? ?? '';
          final data = _weatherCache[name];
          if (data == null) return null;
          return CityWeatherCard(
            name: name,
            isPrimary: name == _primaryCityName,
            data: data,
            onSetPrimary: () => _setPrimaryCity(name),
            onDelete: () => _deleteCity(name),
          );
        })
        .whereType<Widget>()
        .toList();

    Widget body;
    if (_isLoadingWeather && cards.isEmpty) {
      body = const DashboardLoadingView(label: 'Fetching the forecast…');
    } else if (cards.isEmpty) {
      body = DashboardEmptyState(
        icon: Icons.wb_cloudy_outlined,
        tint: DashboardTheme.weather,
        title: _weatherError ?? 'Forecast unavailable',
        message: 'Add a city, or try again in a moment.',
        action: TextButton.icon(
          onPressed: _showCitySearchDialog,
          icon: const Icon(Icons.add_rounded, color: DashboardTheme.weather),
          label: const Text(
            'Add a city',
            style: TextStyle(color: DashboardTheme.weather),
          ),
        ),
      );
    } else {
      body = ListView(children: cards);
    }

    return DashboardSlide(
      metrics: metrics,
      tint: DashboardTheme.weather,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [Expanded(child: body)],
      ),
    );
  }

  Widget _buildPhotosSlide(DashboardMetrics metrics) {
    final url = _photoDeck.currentUrl;
    final photo = url == null
        ? const DashboardEmptyState(
            icon: Icons.photo_outlined,
            tint: DashboardTheme.photos,
            title: 'No photo yet',
            message: 'Add a picture in Gallery to fill this slide.',
          )
        : _photoDeck.holdingError
        ? const DashboardEmptyState(
            icon: Icons.broken_image_outlined,
            tint: DashboardTheme.photos,
            title: 'Photo could not load',
            message: 'The next memory will appear on the next refresh.',
          )
        : MemoryPhotoBackdrop(
            url: url,
            builder: (context, overlayColor) {
              return Stack(
                fit: StackFit.expand,
                children: [
                  HubMemoryImage(
                    key: ValueKey(url),
                    url: url,
                    fit: BoxFit.contain,
                    width: double.infinity,
                    height: double.infinity,
                    onLoadError: _onMemoryPhotoError,
                    loadingBuilder: (context, child, progress) {
                      if (progress == null) return child;
                      return const DashboardLoadingView(
                        label: 'Loading a memory…',
                      );
                    },
                    errorBuilder: (context, error, stack) {
                      return const DashboardLoadingView(
                        label: 'Loading a memory…',
                      );
                    },
                  ),
                  Align(
                    alignment: Alignment.bottomRight,
                    child: Padding(
                      padding: EdgeInsets.all(metrics.isCompact ? 16 : 24),
                      child: Icon(
                        Icons.photo_camera_back,
                        color: overlayColor,
                        size: metrics.isCompact ? 22 : 28,
                      ),
                    ),
                  ),
                ],
              );
            },
          );

    return DashboardSlide(
      metrics: metrics,
      tint: DashboardTheme.photos,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: url == null || _photoDeck.holdingError
                ? DecoratedBox(
                    decoration: memoryPhotoFrameDecoration(
                      fallbackMemoryPhotoBackground,
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(
                        DashboardTheme.radiusLg,
                      ),
                      child: photo,
                    ),
                  )
                : photo,
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(DashboardMetrics metrics) {
    final currentCode = _primaryWeatherCode();
    final weather = _weatherCache[_primaryCityName];
    final temp = (weather?['current']?['temperature_2m'] as num?)?.toDouble();
    final isDay = (weather?['current']?['is_day'] as num?)?.toInt() ?? 1;

    return StreamBuilder<int>(
      stream: _clockTicks,
      builder: (context, _) {
        final now = DateTime.now();
        return SafeArea(
          bottom: false,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              metrics.headerPadH,
              metrics.headerPadTop,
              metrics.headerPadH,
              0,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: [
                          Text(
                            DateFormat('HH:mm').format(now),
                            style: TextStyle(
                              fontSize: metrics.clockSize,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                              height: 1.0,
                              letterSpacing: -1,
                            ),
                          ),
                          if (!metrics.isCompact) ...[
                            const SizedBox(width: 2),
                            Text(
                              DateFormat(':ss').format(now),
                              style: TextStyle(
                                fontSize: metrics.secondsSize,
                                fontWeight: FontWeight.w300,
                                color: DashboardTheme.fade(Colors.white, 0.35),
                                height: 1.0,
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        DateFormat('EEEE, d MMMM').format(now).toUpperCase(),
                        style: TextStyle(
                          color: DashboardTheme.accent,
                          fontSize: metrics.dateSize,
                          letterSpacing: 2.0,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                if (_home != null &&
                    _home!.heatingState != null &&
                    (_home!.heatingPhase == TakeoverPhase.mini ||
                        _home!.heatingPhase == TakeoverPhase.fullAuto ||
                        _home!.heatingPhase == TakeoverPhase.fullManual)) ...[
                  const SizedBox(width: 8),
                  HeatingChip(
                    state: _home!.heatingState!,
                    onTap: _home!.openHeating,
                  ),
                ],
                const SizedBox(width: 12),
                GestureDetector(
                  onTap: () {
                    if (_slides.isEmpty || !_pageController.hasClients) return;
                    final currentRaw = _pageController.page?.round() ?? 0;
                    final currentMod = currentRaw % _slides.length;
                    final distance = _weatherSlideIndex - currentMod;
                    _pageController.animateToPage(
                      currentRaw + distance,
                      duration: const Duration(milliseconds: 600),
                      curve: Curves.easeInOut,
                    );
                  },
                  child: Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: metrics.isCompact ? 10 : 14,
                      vertical: metrics.isCompact ? 8 : 10,
                    ),
                    decoration: BoxDecoration(
                      color: DashboardTheme.fade(Colors.white, 0.07),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: Colors.white12),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        currentCode != null
                            ? DashboardWeatherIcon(
                                code: currentCode,
                                isDay: isDay,
                                size: metrics.isCompact ? 22 : 26,
                              )
                            : Icon(
                                Icons.cloud_rounded,
                                color: Colors.white38,
                                size: metrics.isCompact ? 22 : 26,
                              ),
                        const SizedBox(width: 8),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              temp != null ? '${temp.round()}°' : '--°',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: metrics.isCompact ? 20 : 24,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              _primaryCityName,
                              style: const TextStyle(
                                color: Colors.white38,
                                fontSize: 11,
                                letterSpacing: 0.4,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _confirmTentativeEvent(Map<String, dynamic> event) async {
    final id = event['id']?.toString().trim() ?? '';
    if (id.isEmpty || widget.visibleHubs.isEmpty) {
      throw StateError('This shift cannot be confirmed.');
    }
    final previous = [
      for (final row in _rawEvents) Map<String, dynamic>.from(row),
    ];
    _applyEventStatus(id, 'confirmed');
    try {
      await EventRepository().confirmEvent(widget.visibleHubs.first.key, id);
    } catch (_) {
      if (!mounted) rethrow;
      _rawEvents = previous;
      _eventsAll = [..._rawEvents, ..._projectedBirthdays()];
      _rebuildSlides(_widthOrDefault);
      rethrow;
    }
  }

  Future<void> _markEventTentative(Map<String, dynamic> event) async {
    final id = event['id']?.toString().trim() ?? '';
    if (id.isEmpty || id.startsWith('bday_') || widget.visibleHubs.isEmpty) {
      throw StateError('This shift cannot be marked tentative.');
    }
    final previous = [
      for (final row in _rawEvents) Map<String, dynamic>.from(row),
    ];
    _applyEventStatus(id, 'tentative');
    try {
      await EventRepository().markEventTentative(
        widget.visibleHubs.first.key,
        id,
      );
    } catch (_) {
      if (!mounted) rethrow;
      _rawEvents = previous;
      _eventsAll = [..._rawEvents, ..._projectedBirthdays()];
      _rebuildSlides(_widthOrDefault);
      rethrow;
    }
  }

  void _applyEventStatus(String id, String status) {
    if (!mounted) return;
    _rawEvents = [
      for (final row in _rawEvents)
        if (row['id'] == id) {...row, 'status': status} else row,
    ];
    _eventsAll = [..._rawEvents, ..._projectedBirthdays()];
    _rebuildSlides(_widthOrDefault);
  }

  void _onLookAheadDayTap(DateTime _) {
    _lookAheadDayDetailOpen = true;
    _showControlsOverlay();
  }

  void _onLookAheadDayDetailClosed() {
    _lookAheadDayDetailOpen = false;
    _showControlsOverlay();
  }

  void _showControlsOverlay() {
    setState(() => _showControls = true);
    _controlsHideTimer?.cancel();
    // Keep play–pause visible (and auto-advance paused) while a LOOK AHEAD
    // day card or the voice answer is open, so the same tap both inspects
    // a day and shows controls.
    if (_lookAheadDayDetailOpen ||
        _voice.holdsControls ||
        _shoppingConfirmOpen) {
      return;
    }
    _controlsHideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _showControls = false);
    });
  }

  List<Map<String, dynamic>> _eventsToday() {
    return _eventsOn(_currentDay);
  }

  List<Map<String, dynamic>> _eventsOn(DateTime day) {
    return dashboardEventsOnDay(_eventsAll, day);
  }

  void _dismissVoice() {
    _listenToken++;
    _speech.cancel();
    _voiceQueryController.clear();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _voice = const DashboardVoiceState());
    _showControlsOverlay();
  }

  Future<void> _onMic() async {
    if (_voice.phase == DashboardVoicePhase.listening) {
      _dismissVoice();
      return;
    }

    if (!_speech.isSupported) {
      setState(() {
        _voice = const DashboardVoiceState(
          phase: DashboardVoicePhase.fallback,
          notice: DashboardVoiceState.speechUnavailableNotice,
        );
      });
      _showControlsOverlay();
      return;
    }

    final token = ++_listenToken;
    setState(() => _voice = const DashboardVoiceState.listening());
    _showControlsOverlay();

    DashboardSpeechCapture capture;
    try {
      capture = await _speech.listen();
    } catch (_) {
      capture = const DashboardSpeechCapture(
        outcome: DashboardSpeechOutcome.unavailable,
        message: DashboardVoiceState.speechUnavailableNotice,
      );
    }
    if (!mounted || token != _listenToken) return;
    if (capture.message == 'cancelled') return;

    if (capture.outcome == DashboardSpeechOutcome.transcript &&
        _maybeHandleShopping(capture.transcript)) {
      return;
    }

    final next = _voice.applyCapture(
      capture,
      _eventsToday(),
      today: _currentDay,
      eventsOn: _eventsOn,
    );
    if (next.phase == DashboardVoicePhase.unrecognized &&
        next.transcript.isNotEmpty) {
      _voiceQueryController.text = next.transcript;
    }
    setState(() => _voice = next);
    _showControlsOverlay();
  }

  /// Shopping command heard on the mic or typed in the prompt.
  ///
  /// "add milk and eggs to my shopping list" always counts. Looser forms
  /// ("we need milk", "buy eggs") only count when they are not a calendar
  /// question, so date asks keep working as before.
  ShoppingVoiceCommand? _shoppingCommand(String text) {
    final command = parseShoppingVoiceCommand(text);
    if (command == null) return null;
    if (!command.explicit &&
        dashboardVoiceQuestion(text, today: _currentDay).matched) {
      return null;
    }
    return command;
  }

  bool _maybeHandleShopping(String text) {
    final command = _shoppingCommand(text);
    if (command == null) return false;
    _listenToken++;
    _voiceQueryController.clear();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _voice = const DashboardVoiceState());
    _showControlsOverlay();
    unawaited(_confirmShopping(command.items, heard: text));
    return true;
  }

  TaskRepository? _taskRepo;
  bool _shoppingConfirmOpen = false;

  Future<void> _confirmShopping(
    List<String> items, {
    required String heard,
  }) async {
    // Keep the slideshow still while the confirm box is up.
    _shoppingConfirmOpen = true;
    _showControlsOverlay();
    final confirmed = await ShoppingVoiceConfirmDialog.show(
      context,
      items: items,
      heard: heard,
    );
    _shoppingConfirmOpen = false;
    if (!mounted) return;
    _showControlsOverlay();
    if (confirmed == null || confirmed.isEmpty) return;
    if (widget.visibleHubs.isEmpty) return;
    final hubId = widget.visibleHubs.first.key;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final repo = _taskRepo ??= TaskRepository();
      final result = await repo.addShoppingItems(
        hubId,
        confirmed,
        createdBy: FirebaseAuth.instance.currentUser?.uid,
      );
      if (!mounted) return;
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 3),
          behavior: SnackBarBehavior.floating,
          backgroundColor: Colors.green.shade700,
          content: Text(
            shoppingAddedMessage(result.added, result.alreadyThere),
            style: const TextStyle(fontSize: 20),
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        const SnackBar(
          duration: Duration(seconds: 4),
          behavior: SnackBarBehavior.floating,
          backgroundColor: Colors.redAccent,
          content: Text(
            "Couldn't add to the shopping list. Try again.",
            style: TextStyle(fontSize: 20),
          ),
        ),
      );
    }
  }

  void _submitVoiceQuery(String raw) {
    if (_maybeHandleShopping(raw)) return;
    final next = _voice.answerQuestion(
      raw,
      today: _currentDay,
      eventsOn: _eventsOn,
    );
    if (next.phase == DashboardVoicePhase.answer) {
      FocusManager.instance.primaryFocus?.unfocus();
    }
    setState(() => _voice = next);
    _showControlsOverlay();
  }

  void _showVoiceToday() {
    final next = _voice.showToday(_eventsToday(), day: _currentDay);
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _voice = next);
    _showControlsOverlay();
  }

  void _showVoiceWeek() {
    final day = _voice.answerDay ?? _currentDay;
    setState(() {
      _voice = _voice.showWeekContaining(day, eventsOn: _eventsOn);
    });
    _showControlsOverlay();
  }

  Widget _buildControlsOverlay() {
    return DashboardControlsOverlay(
      visible: _showControls,
      isPlaying: _isPlaying,
      isListening: _voice.phase == DashboardVoicePhase.listening,
      onExit: () => Navigator.pop(context),
      onTogglePlay: () {
        setState(() {
          _isPlaying = !_isPlaying;
          if (_isPlaying) _resumeAutoPlayAt = null;
        });
        _showControlsOverlay();
      },
      onMic: () {
        unawaited(_onMic());
      },
      onOptions: () {
        _listenToken++;
        _speech.cancel();
        _voiceQueryController.clear();
        setState(() {
          _voice = const DashboardVoiceState();
          _showControls = false;
          _isPlaying = false;
        });
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (context) => DashboardOptionsScreen(
              slideDuration: _slideDuration,
              onDurationChanged: (v) {
                setState(() => _slideDuration = v);
                final uid = FirebaseAuth.instance.currentUser?.uid;
                if (uid != null) {
                  FirebaseFirestore.instance.collection('users').doc(uid).set({
                    'dashboardSlideDuration': v,
                  }, SetOptions(merge: true));
                }
              },
              savedCities: _savedCities,
              primaryCity: _primaryCityName,
              onSetPrimary: _setPrimaryCity,
              onDeleteCity: _deleteCity,
              onAddCityTap: _showCitySearchDialog,
              onOpenQuotes: () => _openQuotes(context),
            ),
          ),
        ).then((_) {
          if (!mounted) return;
          setState(() {
            _isPlaying = true;
            _secondsSinceLastSlide = 0;
            _resumeAutoPlayAt = null;
          });
        });
      },
    );
  }

  Widget _buildVoiceLayer(DashboardMetrics metrics) {
    switch (_voice.phase) {
      case DashboardVoicePhase.idle:
      case DashboardVoicePhase.listening:
        return const SizedBox.shrink();
      case DashboardVoicePhase.answer:
        return DashboardVoiceAnswerLayer(
          metrics: metrics,
          state: _voice,
          today: _currentDay,
          palette: _memberPalette,
          onClose: _dismissVoice,
          onShowWeek: _showVoiceWeek,
        );
      case DashboardVoicePhase.fallback:
      case DashboardVoicePhase.unrecognized:
        return DashboardVoicePromptLayer(
          metrics: metrics,
          today: _currentDay,
          notice: _voice.notice,
          controller: _voiceQueryController,
          onClose: _dismissVoice,
          onSubmit: _submitVoiceQuery,
          onShowToday: _showVoiceToday,
        );
    }
  }

  void _startTimer() {
    _slideTimer?.cancel();
    _slideTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (_slides.isEmpty) return;

      if (!_isPlaying || _showControls) {
        _pausedSeconds++;
        if (_pausedSeconds >= 300 && mounted) {
          _listenToken++;
          _speech.cancel();
          setState(() {
            _isPlaying = true;
            _showControls = false;
            _pausedSeconds = 0;
            _resumeAutoPlayAt = null;
            _lookAheadDayDetailOpen = false;
            _voice = const DashboardVoiceState();
          });
        }
        return;
      }
      _pausedSeconds = 0;

      if (_resumeAutoPlayAt != null) {
        if (DateTime.now().isAfter(_resumeAutoPlayAt!)) {
          _resumeAutoPlayAt = null;
          _secondsSinceLastSlide = 0;
        } else {
          return;
        }
      }

      _secondsSinceLastSlide++;
      if (_secondsSinceLastSlide >= _slideDuration) {
        _secondsSinceLastSlide = 0;
        _isAutoAnimating = true;
        final next = (_pageController.page?.round() ?? 0) + 1;
        if (_pageController.hasClients) {
          _pageController
              .animateToPage(
                next,
                duration: const Duration(milliseconds: 800),
                curve: Curves.easeInOut,
              )
              .then((_) => _isAutoAnimating = false);
        }
      }
    });
  }

  void _rebuildSlides(double screenWidth) {
    if (!mounted) return;
    setState(() {
      _slides = _generateSlides(screenWidth);
      _cachedScreenWidth = screenWidth;
    });
    if (_slides.isNotEmpty) _signalResumeReady();
  }

  Future<void> _retryBoot() async {
    setState(() {
      _boot = _DashboardBoot.loading;
      _bootError = '';
    });
    await _initData();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final metrics = DashboardMetrics(size);

    if (_boot == _DashboardBoot.ready &&
        (_slides.isEmpty || (size.width - _cachedScreenWidth).abs() > 1)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _rebuildSlides(size.width);
      });
    }

    late final Widget body;
    if (_boot == _DashboardBoot.loading) {
      body = const DashboardLoadingView();
    } else if (_boot == _DashboardBoot.empty) {
      body = ColoredBox(
        color: DashboardTheme.canvas,
        child: DashboardEmptyState(
          icon: Icons.favorite_outline_rounded,
          title: 'No hub selected',
          message:
              'Open a shared hub from settings, then come back to this wall view.',
          action: FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: DashboardTheme.accent,
            ),
            onPressed: () => Navigator.pop(context),
            child: const Text('Back to LoveHub'),
          ),
        ),
      );
    } else if (_boot == _DashboardBoot.error) {
      body = ColoredBox(
        color: DashboardTheme.canvas,
        child: DashboardEmptyState(
          icon: Icons.wifi_off_rounded,
          title: 'Dashboard needs a moment',
          message: _bootError,
          action: FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: DashboardTheme.accent,
            ),
            onPressed: _retryBoot,
            child: const Text('Try again'),
          ),
        ),
      );
    } else {
      final displaySlides = _slides.isNotEmpty
          ? _slides
          : [const DashboardLoadingView(label: 'Arranging your slides…')];

      body = Stack(
        children: [
          PageView.builder(
            controller: _pageController,
            onPageChanged: (i) {
              setState(() => _currentPageIndex = i % displaySlides.length);
              WebResumeController.instance.dashboardSlideChanged(
                _currentPageIndex,
              );
              if (_currentPageIndex == _birthdaySlideIndex &&
                  _hasBirthdayToday) {
                _confettiController.play();
              }
              if (!_isAutoAnimating) {
                _secondsSinceLastSlide = 0;
                _resumeAutoPlayAt = DateTime.now().add(
                  const Duration(seconds: 30),
                );
              }
            },
            itemBuilder: (context, index) {
              return displaySlides[index % displaySlides.length];
            },
          ),
          _buildHeader(metrics),
          _buildVoiceLayer(metrics),
          _buildControlsOverlay(),
          ..._buildHomeControlLayers(metrics),
          if (_slides.length > 1)
            Positioned(
              left: 0,
              right: 0,
              bottom: 16,
              child: IgnorePointer(
                child: Center(
                  child: DashboardPageDots(
                    count: _slides.length,
                    index: _currentPageIndex % _slides.length,
                  ),
                ),
              ),
            ),
          Align(
            alignment: Alignment.topCenter,
            child: ConfettiWidget(
              confettiController: _confettiController,
              blastDirection: pi / 2,
              maxBlastForce: 5,
              minBlastForce: 2,
              emissionFrequency: 0.05,
              numberOfParticles: 50,
              gravity: 0.1,
              colors: const [
                Colors.pinkAccent,
                Colors.purpleAccent,
                Colors.white,
                Colors.amber,
              ],
            ),
          ),
        ],
      );
    }

    return Scaffold(
      backgroundColor: DashboardTheme.canvas,
      body: GestureDetector(
        onTap: _boot == _DashboardBoot.ready ? _showControlsOverlay : null,
        child: body,
      ),
    );
  }
}

extension _DashboardHomeLayers on _DashboardScreenState {
  List<Widget> _buildHomeControlLayers(DashboardMetrics metrics) {
    final home = _home;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 420);
    final layers = <Widget>[
      Positioned(
        left: 12,
        bottom: 12,
        child: SafeArea(
          child: Material(
            color: DashboardTheme.fade(Colors.white, 0.08),
            shape: const CircleBorder(side: BorderSide(color: Colors.white12)),
            child: IconButton(
              key: const Key('dashboard-home-controls'),
              tooltip: 'Home controls',
              icon: const Icon(Icons.home_rounded, color: Colors.white70),
              onPressed: _openHomeControls,
            ),
          ),
        ),
      ),
    ];
    if (home == null) return layers;

    final spotifyPhase = home.spotifyPhase;
    final showMini =
        spotifyPhase == TakeoverPhase.mini ||
        spotifyPhase == TakeoverPhase.fullAuto ||
        spotifyPhase == TakeoverPhase.fullManual;
    if (showMini && spotifyPhase == TakeoverPhase.mini) {
      layers.add(
        Positioned(
          left: 72,
          right: 16,
          bottom: 12,
          child: SafeArea(
            child: SpotifyMiniBar(
              service: home.spotify,
              state: home.spotifyState,
              onOpen: home.openSpotify,
            ),
          ),
        ),
      );
    }

    final spotifyFull =
        spotifyPhase == TakeoverPhase.fullAuto ||
        spotifyPhase == TakeoverPhase.fullManual;
    layers.add(
      Positioned.fill(
        child: IgnorePointer(
          ignoring: !spotifyFull,
          child: AnimatedSwitcher(
            duration: duration,
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, animation) {
              final slide = Tween<Offset>(
                begin: const Offset(0, 0.08),
                end: Offset.zero,
              ).animate(animation);
              return FadeTransition(
                opacity: animation,
                child: SlideTransition(position: slide, child: child),
              );
            },
            child: spotifyFull
                ? SpotifyTakeoverOverlay(
                    key: const ValueKey('spotify-full'),
                    service: home.spotify,
                    state: home.spotifyState,
                    onMinimise: home.minimiseSpotify,
                  )
                : const SizedBox.shrink(key: ValueKey('spotify-none')),
          ),
        ),
      ),
    );

    final heating = home.heatingState;
    final heatingPhase = home.heatingPhase;
    final heatingFull =
        heatingPhase == TakeoverPhase.fullAuto ||
        heatingPhase == TakeoverPhase.fullManual;
    if (heating != null && heatingFull) {
      layers.add(
        Positioned.fill(
          child: HeatingTakeoverOverlay(
            state: heating,
            onMinimise: home.minimiseHeating,
            onAdjust: home.heating == null
                ? null
                : (d) => unawaited(home.heating!.adjustTarget(d)),
            hiveService: home.heating is HiveHeatingSource
                ? (home.heating! as HiveHeatingSource).service
                : null,
          ),
        ),
      );
    }
    return layers;
  }
}
