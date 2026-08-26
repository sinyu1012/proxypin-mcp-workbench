import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:proxypin/network/bin/configuration.dart';
import 'package:proxypin/network/bin/server.dart';
import 'package:proxypin/network/util/source_address.dart';

abstract interface class CaptureModeRuntime {
  bool get isRunning;

  Future<void> start({required bool localCaptureEnabled});

  Future<void> stop();

  Future<void> setLocalCaptureEnabled(bool enabled);
}

class ProxyServerCaptureModeRuntime implements CaptureModeRuntime {
  final ProxyServer proxyServer;

  ProxyServerCaptureModeRuntime(this.proxyServer);

  Configuration get _configuration => proxyServer.configuration;

  @override
  bool get isRunning => proxyServer.isRunning;

  @override
  Future<void> start({required bool localCaptureEnabled}) async {
    _configuration.enableSystemProxy = localCaptureEnabled;
    if (Platform.isMacOS) {
      if (localCaptureEnabled && !_configuration.chainSystemProxy) {
        throw StateError('请先开启“将当前代理作为唯一上游”，避免本机抓包绕过 Surge 直连');
      }
      _configuration.firstHopProxyMode = localCaptureEnabled;
    }
    await proxyServer.start();
  }

  @override
  Future<void> stop() async {
    await proxyServer.stop();
  }

  @override
  Future<void> setLocalCaptureEnabled(bool enabled) async {
    _configuration.enableSystemProxy = enabled;
    if (Platform.isMacOS) {
      if (enabled && !_configuration.chainSystemProxy) {
        throw StateError('请先开启“将当前代理作为唯一上游”，避免本机抓包绕过 Surge 直连');
      }
      if (_configuration.firstHopProxyMode != enabled) {
        await proxyServer.setFirstHopProxyMode(enabled);
      } else {
        await proxyServer.setSystemProxyEnable(enabled);
      }
      return;
    }
    await proxyServer.setSystemProxyEnable(enabled);
  }
}

class CaptureModeController extends ChangeNotifier {
  final Configuration configuration;
  final CaptureModeRuntime runtime;
  final Future<void> Function() _persist;

  bool _externalEnabled = false;
  bool _localEnabled = false;
  bool _transitioning = false;
  Future<void>? _initialization;

  CaptureModeController({
    required this.configuration,
    required this.runtime,
    Future<void> Function()? persist,
  }) : _persist = persist ?? configuration.flushConfig;

  factory CaptureModeController.forProxyServer(ProxyServer proxyServer) => CaptureModeController(
        configuration: proxyServer.configuration,
        runtime: ProxyServerCaptureModeRuntime(proxyServer),
      );

  bool get externalEnabled => _externalEnabled;

  bool get localEnabled => _localEnabled;

  bool get transitioning => _transitioning;

  bool get anyEnabled => _externalEnabled || _localEnabled;

  bool capturesSource(String? sourceAddress) =>
      isLoopbackSourceAddress(sourceAddress) ? _localEnabled : _externalEnabled;

  Future<void> initialize() => _initialization ??= _runTransition(() async {
        if (!configuration.startup) {
          configuration.externalCaptureEnabled = false;
          configuration.localCaptureEnabled = false;
          configuration.enableSystemProxy = false;
          if (configuration.systemProxyBackup == null && Platform.isMacOS) {
            configuration.firstHopProxyMode = false;
          }
          await _persist();
          return;
        }

        final external = configuration.externalCaptureEnabled;
        final local = configuration.localCaptureEnabled;
        final needsRecovery = configuration.systemProxyBackup != null;
        _externalEnabled = external;
        _localEnabled = local;
        notifyListeners();

        if (!external && !local && !needsRecovery) {
          configuration.enableSystemProxy = false;
          if (Platform.isMacOS) configuration.firstHopProxyMode = false;
          await _persist();
          return;
        }

        try {
          await runtime.start(localCaptureEnabled: local);
          if (!external && !local && needsRecovery) {
            await runtime.stop();
          }
          await _persist();
        } catch (error, stackTrace) {
          _externalEnabled = false;
          _localEnabled = false;
          notifyListeners();
          Error.throwWithStackTrace(error, stackTrace);
        }
      });

  Future<void> setExternalEnabled(bool enabled) => _runTransition(() async {
        if (_externalEnabled == enabled) return;
        final previousConfiguration = configuration.externalCaptureEnabled;

        if (enabled) {
          configuration.externalCaptureEnabled = true;
          _externalEnabled = true;
          notifyListeners();
          try {
            if (!runtime.isRunning) {
              await runtime.start(localCaptureEnabled: _localEnabled);
            }
          } catch (error, stackTrace) {
            configuration.externalCaptureEnabled = previousConfiguration;
            _externalEnabled = false;
            notifyListeners();
            await _persistBestEffort();
            Error.throwWithStackTrace(error, stackTrace);
          }
          await _persist();
          return;
        }

        if (!_localEnabled) {
          try {
            await runtime.stop();
          } catch (error, stackTrace) {
            Error.throwWithStackTrace(error, stackTrace);
          }
        }
        configuration.externalCaptureEnabled = false;
        _externalEnabled = false;
        notifyListeners();
        await _persist();
      });

  Future<void> setLocalEnabled(bool enabled) => _runTransition(() async {
        if (_localEnabled == enabled) return;
        final previousLocalPreference = configuration.localCaptureEnabled;
        final previousSystemProxy = configuration.enableSystemProxy;
        final previousFirstHop = configuration.firstHopProxyMode;

        if (enabled) {
          configuration.localCaptureEnabled = true;
          _localEnabled = true;
          notifyListeners();
          try {
            if (runtime.isRunning) {
              await runtime.setLocalCaptureEnabled(true);
            } else {
              await runtime.start(localCaptureEnabled: true);
            }
          } catch (error, stackTrace) {
            configuration.localCaptureEnabled = previousLocalPreference;
            configuration.enableSystemProxy = previousSystemProxy;
            configuration.firstHopProxyMode = previousFirstHop;
            _localEnabled = false;
            notifyListeners();
            await _persistBestEffort();
            Error.throwWithStackTrace(error, stackTrace);
          }
          await _persist();
          return;
        }

        configuration.localCaptureEnabled = false;
        try {
          await runtime.setLocalCaptureEnabled(false);
        } catch (error, stackTrace) {
          configuration.localCaptureEnabled = previousLocalPreference;
          configuration.enableSystemProxy = previousSystemProxy;
          configuration.firstHopProxyMode = previousFirstHop;
          await _persistBestEffort();
          Error.throwWithStackTrace(error, stackTrace);
        }

        _localEnabled = false;
        notifyListeners();
        if (!_externalEnabled) {
          await runtime.stop();
        }
        await _persist();
      });

  Future<void> _runTransition(Future<void> Function() operation) async {
    if (_transitioning) throw StateError('抓包模式正在切换，请稍候');
    _transitioning = true;
    notifyListeners();
    try {
      await operation();
    } finally {
      _transitioning = false;
      notifyListeners();
    }
  }

  Future<void> _persistBestEffort() async {
    try {
      await _persist();
    } catch (_) {
      // Preserve the original transition error. A later successful toggle
      // will retry persisting the complete mode state.
    }
  }
}
