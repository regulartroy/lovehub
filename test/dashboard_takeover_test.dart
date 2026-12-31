import 'package:flutter_test/flutter_test.dart';
import 'package:lovehub/kiosk/dashboard_takeover.dart';

void main() {
  final t0 = DateTime(2026, 12, 31, 0, 30);
  DateTime at(int seconds) => t0.add(Duration(seconds: seconds));

  group('Spotify takeover timing', () {
    test('track already mid-play on first load shows only the mini bar', () {
      final logic = SpotifyTakeoverLogic();
      logic.update(playing: true, trackKey: 'a', now: t0);
      expect(logic.phase(t0), TakeoverPhase.mini);
      expect(logic.phase(at(60)), TakeoverPhase.mini);
    });

    test('new track takes over for 30 seconds then minimises', () {
      final logic = SpotifyTakeoverLogic();
      logic.update(playing: true, trackKey: 'a', now: t0);
      logic.update(playing: true, trackKey: 'b', now: at(10));
      expect(logic.phase(at(10)), TakeoverPhase.fullAuto);
      expect(logic.phase(at(39)), TakeoverPhase.fullAuto);
      expect(logic.phase(at(40)), TakeoverPhase.mini);
    });

    test('playback starting takes over', () {
      final logic = SpotifyTakeoverLogic();
      logic.update(playing: false, trackKey: null, now: t0);
      expect(logic.phase(t0), TakeoverPhase.hidden);
      logic.update(playing: true, trackKey: 'a', now: at(5));
      expect(logic.phase(at(5)), TakeoverPhase.fullAuto);
    });

    test('mini bar hides after grace when playback stops, blips do not', () {
      final logic = SpotifyTakeoverLogic();
      logic.update(playing: true, trackKey: 'a', now: t0);
      logic.update(playing: false, trackKey: 'a', now: at(5));
      expect(logic.phase(at(8)), TakeoverPhase.mini);
      logic.update(playing: true, trackKey: 'a', now: at(9));
      expect(logic.phase(at(9)), TakeoverPhase.mini, reason: 'blip resume');
      logic.update(playing: false, trackKey: 'a', now: at(20));
      expect(logic.phase(at(25)), TakeoverPhase.mini);
      expect(logic.phase(at(30)), TakeoverPhase.hidden);
    });

    test('manual open stays until minimised', () {
      final logic = SpotifyTakeoverLogic();
      logic.update(playing: true, trackKey: 'a', now: t0);
      logic.openManually(at(1));
      expect(logic.phase(at(120)), TakeoverPhase.fullManual);
      logic.minimise(at(121));
      expect(logic.phase(at(121)), TakeoverPhase.mini);
    });
  });

  group('Heating takeover timing', () {
    test('first state does not take over and shows no chip', () {
      final logic = HeatingTakeoverLogic();
      logic.update(connected: true, signature: '20|schedule|-', now: t0);
      expect(logic.phase(t0), TakeoverPhase.hidden);
    });

    test('target change takes over for 30s then shows chip', () {
      final logic = HeatingTakeoverLogic();
      logic.update(connected: true, signature: '20|schedule|-', now: t0);
      logic.update(connected: true, signature: '21|schedule|-', now: at(5));
      expect(logic.phase(at(5)), TakeoverPhase.fullAuto);
      expect(logic.phase(at(34)), TakeoverPhase.fullAuto);
      expect(logic.phase(at(35)), TakeoverPhase.mini);
    });

    test('same signature (current temp drift) does nothing', () {
      final logic = HeatingTakeoverLogic();
      logic.update(connected: true, signature: '20|schedule|-', now: t0);
      logic.update(connected: true, signature: '20|schedule|-', now: at(60));
      expect(logic.phase(at(60)), TakeoverPhase.hidden);
    });
  });
}
