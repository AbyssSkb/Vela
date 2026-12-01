import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela/incoming_offer_prompt.dart';
import 'package:vela/l10n/generated/app_localizations.dart';
import 'package:vela/peer_confirmation.dart';
import 'package:vela/src/rust/api/node.dart';

class PendingOffer implements IncomingRequest {
  final closed = Completer<void>();

  @override
  Future<void> waitForConnectionClose() => closed.future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const channel = MethodChannel('vela/background');

  test('only a matching notification button can decide this offer', () async {
    final prompt = IncomingOfferPrompt(channel, notificationId: 'current');
    prompt.notificationDecision('invalid payload');
    prompt.notificationDecision({'id': 'previous', 'accepted': true});
    prompt.notificationDecision({'id': 'current', 'accepted': 'yes'});
    expect(prompt.decidedAction, isNull);
    prompt.notificationDecision({'id': 'current', 'accepted': false});
    prompt.notificationDecision({'id': 'current', 'accepted': true});
    prompt.becameVisible();
    expect(await prompt.decidedAction, BackgroundOfferAction.decline);
  });

  test('returning to the app takes precedence over a later button', () async {
    final prompt = IncomingOfferPrompt(channel, notificationId: 'current');
    prompt.becameVisible();
    prompt.notificationDecision({'id': 'current', 'accepted': true});
    expect(await prompt.decidedAction, BackgroundOfferAction.showDialog);
  });

  for (final finish in ['notification', 'dialog', 'disconnect']) {
    testWidgets('the offer follows visibility and resolves once via $finish', (
      tester,
    ) async {
      final messages = <MethodCall>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        messages.add(call);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      late BuildContext home;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              home = context;
              return const Scaffold();
            },
          ),
        ),
      );
      final prompt = IncomingOfferPrompt(
        channel,
        notificationId: 'same-offer',
        migrateNotifications: true,
      );
      final offer = PendingOffer();
      final decision = prompt.confirm(
        home,
        offer: offer,
        senderName: () => 'Phone',
        contentName: 'photo.jpg',
        batchFiles: [],
        size: '1 KB',
        inBackground: false,
        autoAccept: false,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('accept-offer')), findsOneWidget);
      expect(messages, isEmpty);
      prompt.becameHidden();
      await tester.pump();
      expect(messages.single.arguments['id'], 'same-offer');
      prompt.becameVisible();
      await tester.pump();
      expect(messages.last.method, 'clearOffer');
      expect(
        prompt.notificationDecision({'id': 'same-offer', 'accepted': true}),
        isFalse,
      );
      prompt.becameHidden();
      await tester.pump();
      expect(messages.last.arguments['id'], 'same-offer');
      switch (finish) {
        case 'notification':
          expect(
            prompt.notificationDecision({'id': 'same-offer', 'accepted': true}),
            isTrue,
          );
          expect(
            prompt.notificationDecision({
              'id': 'same-offer',
              'accepted': false,
            }),
            isFalse,
          );
        case 'dialog':
          prompt.becameVisible();
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('accept-offer')));
        case 'disconnect':
          offer.closed.complete();
      }
      await tester.pumpAndSettle();
      expect(
        await decision,
        finish == 'disconnect'
            ? PeerDecision.connectionClosed
            : PeerDecision.accepted,
      );
      expect(find.byKey(const ValueKey('accept-offer')), findsNothing);
      expect(messages.last.method, 'clearOffer');
      expect(
        messages
            .where((call) => call.method == 'offer')
            .map((call) => call.arguments['id']),
        ['same-offer', 'same-offer'],
      );
      prompt.becameHidden();
      await tester.pump();
      expect(messages.last.method, 'clearOffer');
      expect(
        prompt.notificationDecision({'id': 'same-offer', 'accepted': true}),
        isFalse,
      );
    });
  }
}
