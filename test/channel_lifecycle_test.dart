import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/channel/channel.dart';
import 'package:proxypin/network/channel/channel_context.dart';
import 'package:proxypin/network/channel/channel_dispatcher.dart';

void main() {
  test('peer disconnect closes the local socket', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final acceptedFuture = server.first;
    final client = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    final accepted = await acceptedFuture;
    final channel = Channel(accepted);
    final inactive = Completer<void>();

    channel.dispatcher.channelHandle(RawCodec(), _InactiveHandler(inactive));
    channel.listen(ChannelContext());

    await client.close();
    await inactive.future.timeout(const Duration(seconds: 1));
    await accepted.done.timeout(const Duration(seconds: 1));

    expect(channel.isClosed, isTrue);
    await server.close();
  });
}

class _InactiveHandler extends ChannelHandler<Object> {
  final Completer<void> inactive;

  _InactiveHandler(this.inactive);

  @override
  void channelInactive(ChannelContext channelContext, Channel channel) {
    inactive.complete();
  }
}
