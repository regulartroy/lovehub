import 'package:cloud_firestore/cloud_firestore.dart';

import '../models/event_model.dart';
import '../services/event_sanity.dart';
import '../services/hub_collection.dart';

/// A hub event as the kiosk agenda shows it.
class KioskEvent {
  const KioskEvent({
    required this.id,
    required this.title,
    required this.start,
    required this.end,
    required this.allDay,
    required this.tentative,
    required this.isShift,
    required this.category,
  });

  final String id;
  final String title;
  final DateTime start;
  final DateTime end;
  final bool allDay;
  final bool tentative;
  final bool isShift;
  final String category;

  factory KioskEvent.fromModel(EventModel e) => KioskEvent(
    id: e.id,
    title: e.summary,
    start: e.start,
    end: e.end,
    allDay: e.allDay,
    tentative: e.isTentative,
    isShift: isShiftEvent(
      source: e.source,
      category: e.category,
      title: e.summary,
    ),
    category: e.category,
  );
}

/// Work shifts: Concorde rota imports, or anything filed as work.
bool isShiftEvent({String? source, String? category, String? title}) {
  final s = (source ?? '').toLowerCase();
  final c = (category ?? '').toLowerCase();
  final t = (title ?? '').trim().toLowerCase();
  return s == 'c2-rota' ||
      s == 'seb' ||
      c == 'work' ||
      c == 'shift' ||
      c == 'rota' ||
      t.startsWith('c2');
}

DateTime _dayStart(DateTime d) => DateTime(d.year, d.month, d.day);

bool _overlapsDay(KioskEvent e, DateTime day) {
  final start = _dayStart(day);
  final end = DateTime(day.year, day.month, day.day + 1);
  // An event ending exactly at midnight belongs to the day before.
  final eEnd = e.end.isAfter(e.start) ? e.end : e.start;
  final startsBeforeEnd = e.start.isBefore(end);
  final endsAfterStart =
      eEnd.isAfter(start) ||
      (!eEnd.isAfter(e.start) && !e.start.isBefore(start));
  return startsBeforeEnd && endsAfterStart;
}

/// Today's and upcoming events for the kiosk, split for display.
class KioskAgenda {
  const KioskAgenda({required this.today, required this.upcoming});

  final List<KioskEvent> today;

  /// Events starting after today, within [upcomingDays], soonest first.
  final List<KioskEvent> upcoming;

  factory KioskAgenda.build(
    Iterable<KioskEvent> events,
    DateTime now, {
    int upcomingDays = 7,
  }) {
    final today = <KioskEvent>[];
    final upcoming = <KioskEvent>[];
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    final horizon = DateTime(now.year, now.month, now.day + 1 + upcomingDays);
    for (final e in events) {
      if (_overlapsDay(e, now)) {
        today.add(e);
      } else if (!e.start.isBefore(tomorrow) && e.start.isBefore(horizon)) {
        upcoming.add(e);
      }
    }
    int byStart(KioskEvent a, KioskEvent b) => a.start.compareTo(b.start);
    today.sort(byStart);
    upcoming.sort(byStart);
    return KioskAgenda(today: today, upcoming: upcoming);
  }
}

/// Live events from the active hub (read-only).
Stream<List<KioskEvent>> watchHubKioskEvents(String hubId, {DateTime? now}) {
  final from = (now ?? DateTime.now()).subtract(const Duration(days: 2));
  return FirebaseFirestore.instance
      .collection(kHubsCollection)
      .doc(hubId)
      .collection('events')
      .where('start', isGreaterThan: Timestamp.fromDate(from))
      .orderBy('start')
      .snapshots()
      .map((snap) {
        final safe = sanitizeEventMaps(
          snap.docs.map((d) => {'id': d.id, ...d.data()}),
        );
        final out = <KioskEvent>[];
        for (final m in safe) {
          try {
            out.add(
              KioskEvent.fromModel(
                EventModel.fromMap(m, id: (m['id'] ?? '').toString()),
              ),
            );
          } catch (_) {}
        }
        return out;
      });
}

/// The signed-in user's active hub, same rule as the main screen: the saved
/// `activeHubId` if still joined, otherwise the first hub by name.
({String id, String name})? pickActiveHub(Map<String, dynamic>? userDoc) {
  if (userDoc == null) return null;
  final joined = Map<String, dynamic>.from(
    (userDoc['joinedHubs'] as Map?) ?? const {},
  );
  if (joined.isEmpty) return null;
  String nameOf(String id) {
    final v = joined[id];
    if (v is Map && v['name'] != null) return v['name'].toString();
    return 'LoveHub';
  }

  final active = userDoc['activeHubId'];
  if (active is String && joined.containsKey(active)) {
    return (id: active, name: nameOf(active));
  }
  final keys = joined.keys.toList()
    ..sort(
      (a, b) => nameOf(a).toLowerCase().compareTo(nameOf(b).toLowerCase()),
    );
  return (id: keys.first, name: nameOf(keys.first));
}
