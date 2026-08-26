/*
 * Copyright 2023 Hongen Wang
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:proxypin/network/bin/capture_mode.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/ui/component/utils.dart';
import 'package:proxypin/ui/component/multi_window.dart';
import 'package:proxypin/ui/desktop/toolbar/phone_connect.dart';
import 'package:proxypin/ui/desktop/setting/setting.dart';
import 'package:proxypin/ui/desktop/ssl/ssl.dart';
import 'package:proxypin/ui/configuration.dart';
import 'package:proxypin/ui/launch/launch.dart';
import 'package:proxypin/utils/desktop_tray.dart';
import 'package:proxypin/utils/ip.dart';
import 'package:window_manager/window_manager.dart';
import 'package:proxypin/l10n/app_localizations.dart';

import '../request/list.dart';

/// @author wanghongen
/// 2023/10/8
class Toolbar extends StatefulWidget {
  final ProxyServer proxyServer;
  final GlobalKey<DesktopRequestListState> requestListStateKey;
  final CaptureModeController captureModes;

  const Toolbar(this.proxyServer, this.requestListStateKey, this.captureModes, {super.key});

  @override
  State<StatefulWidget> createState() {
    return _ToolbarState();
  }
}

class _ToolbarState extends State<Toolbar> {
  AppLocalizations get localizations => AppLocalizations.of(context)!;

  Future<void> _onClear() async {
    if (AppConfiguration.current?.clearConfirm != true) {
      widget.requestListStateKey.currentState?.clean();
      return;
    }

    showConfirmDialog(context, title: localizations.clearConfirm, onConfirm: () {
      widget.requestListStateKey.currentState?.clean();
    });
  }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(onKeyEvent);
  }

  bool onKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent) {
      return false;
    }

    if (HardwareKeyboard.instance.isLogicalKeyPressed(LogicalKeyboardKey.escape)) {
      if (ModalRoute.of(context)?.isCurrent == false) {
        Navigator.maybePop(context);
        return true;
      }
    }

    if (HardwareKeyboard.instance.isMetaPressed && event.logicalKey == LogicalKeyboardKey.keyW) {
      windowManager.blur();
      return true;
    }

    if (HardwareKeyboard.instance.isMetaPressed && event.logicalKey == LogicalKeyboardKey.keyQ) {
      // Cmd+Q is an explicit quit even when the red close button is configured
      // to minimize to tray. The registered handler restores first-hop state
      // before destroying the listener and window.
      unawaited(_requestQuit());
      return true;
    }

    return false;
  }

  Future<void> _requestQuit() async {
    try {
      await DesktopTrayManager.instance.requestQuit();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.toString()), duration: const Duration(seconds: 9)),
      );
    }
  }

  Future<void> _toggleCaptureMode({required bool local, required bool enabled}) async {
    try {
      if (local) {
        await widget.captureModes.setLocalEnabled(enabled);
      } else {
        await widget.captureModes.setExternalEnabled(enabled);
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.toString()), duration: const Duration(seconds: 9)),
      );
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(onKeyEvent);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(children: [
      Padding(padding: EdgeInsets.only(left: Platform.isMacOS ? 83 : 20)),
      SocketLaunch(proxyServer: widget.proxyServer, startup: false, showButton: false),
      ListenableBuilder(
        listenable: widget.captureModes,
        builder: (_, __) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _CaptureModeButton(
              key: const ValueKey('external-capture-toggle'),
              label: localizations.requests,
              enabled: widget.captureModes.externalEnabled,
              transitioning: widget.captureModes.transitioning,
              onPressed: (enabled) => _toggleCaptureMode(local: false, enabled: enabled),
            ),
            const SizedBox(width: 4),
            _CaptureModeButton(
              key: const ValueKey('local-capture-toggle'),
              label: localizations.localCapture,
              enabled: widget.captureModes.localEnabled,
              transitioning: widget.captureModes.transitioning,
              onPressed: (enabled) => _toggleCaptureMode(local: true, enabled: enabled),
            ),
          ],
        ),
      ),
      const Padding(padding: EdgeInsets.only(left: 12)),
      IconButton(tooltip: localizations.clear, icon: const Icon(Icons.delete_outline, size: 21), onPressed: _onClear),
      const Padding(padding: EdgeInsets.only(left: 18)),
      SslWidget(proxyServer: widget.proxyServer), // SSL配置
      const Padding(padding: EdgeInsets.only(left: 18)),
      TextButton.icon(
        onPressed: () => MultiWindow.openWindow('Mock 规则', 'RequestRewriteWidget', size: const Size(900, 760)),
        icon: const Icon(Icons.folder_copy_outlined, size: 20),
        label: const Text('Mock'),
      ),
      const Padding(padding: EdgeInsets.only(left: 12)),
      Setting(proxyServer: widget.proxyServer, captureModes: widget.captureModes), // 设置
      const Padding(padding: EdgeInsets.only(left: 18)),
      IconButton(
          tooltip: localizations.mobileConnect,
          icon: const Icon(Icons.phone_iphone_outlined, size: 21),
          onPressed: () async {
            final ips = await localIps(readCache: false);
            phoneConnect(ips, widget.proxyServer.port);
          }),
      const Padding(padding: EdgeInsets.only(left: 10)),
    ]);
  }

  void phoneConnect(List<String> hosts, int port) {
    showDialog(
        context: context,
        builder: (context) {
          return PhoneConnect(proxyServer: widget.proxyServer, hosts: hosts);
        });
  }
}

class _CaptureModeButton extends StatelessWidget {
  final String label;
  final bool enabled;
  final bool transitioning;
  final ValueChanged<bool> onPressed;

  const _CaptureModeButton({
    super.key,
    required this.label,
    required this.enabled,
    required this.transitioning,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final color = enabled ? Colors.red : Theme.of(context).colorScheme.primary;
    return Tooltip(
      message: '${enabled ? AppLocalizations.of(context)!.stop : AppLocalizations.of(context)!.start} $label',
      child: TextButton.icon(
        style: TextButton.styleFrom(
          foregroundColor: color,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          minimumSize: const Size(0, 34),
        ),
        onPressed: transitioning ? null : () => onPressed(!enabled),
        icon: transitioning
            ? const SizedBox.square(dimension: 15, child: CircularProgressIndicator(strokeWidth: 1.8))
            : Icon(enabled ? Icons.stop : Icons.play_arrow_sharp, size: 20),
        label: Text(label, style: const TextStyle(fontSize: 13)),
      ),
    );
  }
}
