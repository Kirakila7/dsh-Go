import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart';
import 'package:dsh_app/ui/chat/widgets/artifact_card.dart';
import 'package:dsh_app/ui/files/files_page.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';
import 'support/files_harness.dart';

// Tap the same rows as a user. Keep the preview router, materialization and
// player controls real; only the platform channels are test doubles.
const _phones = TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS});

Future<List<MethodCall>> _pump(WidgetTester tester, Widget home, String name, {Future<void>? ready}) async {
  usePhoneView(tester);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  final calls = <MethodCall>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(const MethodChannel('dsh/files'), (call) async {
    calls.add(call);
    if (call.method == 'resolveGuest') return '/local/$name';
    return null;
  });
  var playing = false;
  messenger.setMockMethodCallHandler(const MethodChannel('dsh/media_video'), (call) async {
    calls.add(call);
    switch (call.method) {
      case 'open':
        await ready;
        final audio = call.arguments['audio'] == true;
        return {
          'texture': 17,
          'width': audio ? 0 : 480,
          'height': audio ? 0 : 320,
          'durationMs': 60000,
          if (audio) 'title': 'Track 1',
        };
      case 'play':
        playing = true;
      case 'pause':
        playing = false;
      case 'state':
        return {'positionMs': 0, 'durationMs': 60000, 'playing': playing};
    }
    return null;
  });
  messenger.setMockMethodCallHandler(const MethodChannel('dsh/media'), (call) async {
    calls.add(call);
    if (call.method == 'saveVideoFile') throw PlatformException(code: 'permission');
    return true;
  });
  await tester.pumpWidget(
    filesApp(
      home,
      MemoryWorkspace(files: {name: 'media'}),
      overrides: [
        operatingSystemProvider.overrideWithValue(defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android'),
      ],
    ),
  );
  await pumpFrames(tester);
  expect(calls, isEmpty);
  await tester.tap(find.text(name));
  await pumpFrames(tester, 10);
  return calls;
}

void main() {
  testWidgets('chat file card opens a local video and explains a denied gallery save', (tester) async {
    const card = Scaffold(
      body: ArtifactCard(
        sessionId: 's1',
        group: TurnArtifacts(
          turn: 1,
          endSeq: 2,
          files: [Artifact(path: '/root/work/clip.MOV', origin: ArtifactOrigin.delivered, turn: 1)],
        ),
      ),
    );
    final calls = await _pump(tester, card, 'clip.MOV');
    expect(find.byType(Texture), findsOneWidget);
    // The screen is black even when opened from a light chat theme.
    for (final label in ['clip.MOV', '0:00']) {
      final foreground = DefaultTextStyle.of(tester.element(find.text(label))).style.color!;
      final luminance = Color.alphaBlend(foreground, Colors.black).computeLuminance();
      expect((luminance + 0.05) / 0.05, greaterThanOrEqualTo(4.5), reason: 'Video text contrast for $label');
    }
    expect(calls.singleWhere((c) => c.method == 'open').arguments, {'path': '/local/clip.MOV'});
    expect(calls.singleWhere((c) => c.method == 'play').arguments, {'texture': 17});
    await tester.tap(find.byTooltip(appL10n.mediaVideoPause));
    await pumpFrames(tester);
    expect(find.byTooltip(appL10n.mediaVideoPlay), findsOneWidget);
    await tester.tap(find.byTooltip(appL10n.chatSaveToPhotos));
    await pumpFrames(tester);
    expect(calls.singleWhere((c) => c.method == 'saveVideoFile').arguments, {
      'path': '/local/clip.MOV',
      'name': 'clip.MOV',
    });
    expect(
      find.text(defaultTargetPlatform == TargetPlatform.iOS ? appL10n.iosPhotosDenied : appL10n.chatImageStorageDenied),
      findsOneWidget,
    );
    await tester.tap(find.text(appL10n.chatGoToSettings));
    await pumpFrames(tester);
    expect(calls.lastWhere((c) => c.method != 'state').method, 'openSettings');
    await tester.binding.handlePopRoute();
    await pumpFrames(tester);
    expect(calls.last.method, 'close');
  }, variant: _phones);

  testWidgets('workspace audio opens in the player and distinguishes an explicit replay', (tester) async {
    final calls = await _pump(tester, const WorkspaceFilesPage(sessionId: 's1'), 'sound.m4a');
    expect(find.text('Track 1'), findsOneWidget);
    expect(calls.singleWhere((c) => c.method == 'open').arguments, {'path': '/local/sound.m4a', 'audio': true});
    expect(find.byType(Texture), findsNothing);
    await tester.tap(find.byTooltip(appL10n.mediaVideoPause));
    await pumpFrames(tester);
    await tester.tap(find.byTooltip(appL10n.mediaVideoPlay));
    await pumpFrames(tester);
    expect(calls.where((c) => c.method == 'play').map((c) => c.arguments), [
      {'texture': 17},
      {'texture': 17, 'userInitiated': true},
    ]);
    await tester.tap(find.byKey(const ValueKey('audio-forward')));
    await pumpFrames(tester);
    expect(calls.singleWhere((c) => c.method == 'seek').arguments, {'texture': 17, 'positionMs': 15000});
    await tester.tap(find.byKey(const ValueKey('media-speed')));
    await pumpFrames(tester);
    expect(calls.singleWhere((c) => c.method == 'speed').arguments, {'texture': 17, 'speed': 1.25});
    await tester.binding.handlePopRoute();
    await pumpFrames(tester);
    expect(calls.last.method, 'close');
    expect(previewModeOf('score.midi'), PreviewMode.unsupported);
    expect(previewModeOf('score.mid'), PreviewMode.unsupported);
  }, variant: _phones);

  for (final name in ['clip.mp4', 'song.mp3']) {
    testWidgets('leaving during preparation cancels autoplay for $name', (tester) async {
      final ready = Completer<void>();
      final calls = await _pump(tester, const WorkspaceFilesPage(sessionId: 's1'), name, ready: ready.future);
      expect(calls.where((c) => c.method == 'open'), hasLength(1));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      ready.complete();
      await pumpFrames(tester);
      expect(calls.where((c) => c.method == 'play'), isEmpty);
      await tester.tap(find.byTooltip(appL10n.mediaVideoPlay));
      await pumpFrames(tester);
      expect(calls.singleWhere((c) => c.method == 'play').arguments, {'texture': 17, 'userInitiated': true});
      await tester.binding.handlePopRoute();
      await pumpFrames(tester);
      expect(calls.last.method, 'close');
    }, variant: _phones);
  }
}
