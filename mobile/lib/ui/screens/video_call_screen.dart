import 'dart:async';

import 'package:agora_rtc_engine/agora_rtc_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/config.dart';
import '../../core/theme.dart';
import '../../data/api_client.dart' show friendlyError;
import '../../data/models.dart';
import '../../state/providers.dart';
import '../widgets/common.dart';
import 'jeevan_routes_screens.dart';
import 'settings_screen.dart';

/// Live Agora RTC Telemedicine & Emergency Responder Video Room.
class VideoCallScreen extends ConsumerStatefulWidget {
  const VideoCallScreen({
    super.key,
    required this.channelId,
    this.title = 'Emergency Telemedicine',
  });

  final String channelId;
  final String title;

  @override
  ConsumerState<VideoCallScreen> createState() => _VideoCallScreenState();
}

class _VideoCallScreenState extends ConsumerState<VideoCallScreen>
    with SingleTickerProviderStateMixin {
  /// Agora's engine is a process-wide singleton. A new call must wait for the
  /// previous one to finish releasing it, otherwise the native layer can crash.
  static Future<void> _pendingRelease = Future<void>.value();

  RtcSession? _session;
  String? _error;
  bool _loading = true;
  RtcEngine? _engine;
  RtcEngineEventHandler? _handler;

  /// True only after initialize + enableVideo + startPreview have all finished.
  /// Video views are never built before this, which prevents native crashes
  /// when the screen rebuilds (e.g. on every vitals update) mid-initialisation.
  bool _engineReady = false;
  bool _joining = false;
  bool _ending = false;
  bool _localJoined = false;
  int? _remoteUid;
  bool _remoteVideoOn = true;
  String _connectionStatus = 'Preparing call';
  String? _rtcError;
  Timer? _joinWatchdog;
  bool _renewingToken = false;

  bool _micMuted = false;
  bool _camOff = false;
  bool _cameraDenied = false;
  bool _speakerOn = true;
  bool _frontCamera = true;

  Timer? _timer;
  Duration _elapsed = Duration.zero;
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat(reverse: true);

  @override
  void initState() {
    super.initState();
    _joinChannel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _localJoined) {
        setState(() => _elapsed += const Duration(seconds: 1));
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _joinWatchdog?.cancel();
    _pulse.dispose();
    // Release the engine asynchronously, after a short grace period so the
    // native video renderers are gone before the engine is freed.
    unawaited(_teardownEngine(delay: const Duration(milliseconds: 350)));
    super.dispose();
  }

  void _safeSetState(VoidCallback fn) {
    if (mounted) setState(fn);
  }

  Future<void> _joinChannel({bool retryNotReady = true}) async {
    if (_joining || _ending) return;
    _joining = true;
    _joinWatchdog?.cancel();
    _safeSetState(() {
      _loading = true;
      _error = null;
      _rtcError = null;
      _localJoined = false;
      _remoteUid = null;
      _elapsed = Duration.zero;
      _connectionStatus = 'Preparing call';
    });
    try {
      // Remove any previous engine (Retry path) before building a new one.
      await _teardownEngine();
      if (!mounted) return;

      final session =
          await ref.read(apiProvider).createRtcChannel(widget.channelId);
      if (!mounted) return;
      if (session.appId.isEmpty || session.token.isEmpty) {
        throw StateError(
            'The video service returned an incomplete call token. Please retry.');
      }
      _safeSetState(() {
        _session = session;
        _connectionStatus = 'Connecting to call';
      });
      await _connectAgora(session);
    } catch (e) {
      final engineNotReady = e.toString().contains('AgoraRtcException(-3,');
      if (engineNotReady && retryNotReady && mounted) {
        _safeSetState(() {
          _connectionStatus = 'Restarting the video service';
          _error = null;
        });
        await _teardownEngine();
        await Future<void>.delayed(const Duration(milliseconds: 400));
        _joining = false;
        await _joinChannel(retryNotReady: false);
        return;
      }
      await _teardownEngine();
      _safeSetState(() {
        _error = engineNotReady
            ? 'Agora could not initialize the RTC engine after a restart (error -3). Check app permissions and the configured Agora app ID.'
            : friendlyError(e);
        _loading = false;
        _connectionStatus = 'Call connection failed';
      });
    } finally {
      _joining = false;
    }
  }

  Future<void> _connectAgora(RtcSession session) async {
    final permissions =
        await [Permission.camera, Permission.microphone].request();
    if (permissions[Permission.microphone]?.isGranted != true) {
      throw StateError(
          'Microphone access is needed for the call. Allow it in Settings > Apps > Jeevan > Permissions.');
    }
    _cameraDenied = permissions[Permission.camera]?.isGranted != true;
    if (_cameraDenied) _camOff = true;

    await _pendingRelease;
    if (!mounted) return;

    final engine = createAgoraRtcEngine();
    _engine = engine;
    await engine.initialize(RtcEngineContext(
      appId: session.appId,
      channelProfile: ChannelProfileType.channelProfileCommunication,
    ));

    final handler = RtcEngineEventHandler(
      onJoinChannelSuccess: (connection, elapsed) {
        _joinWatchdog?.cancel();
        _safeSetState(() {
          _localJoined = true;
          _connectionStatus =
              _remoteUid == null ? 'Waiting for participant' : 'Connected';
        });
      },
      onConnectionStateChanged: (connection, state, reason) {
        switch (state) {
          case ConnectionStateType.connectionStateConnecting:
            if (!_localJoined) {
              _safeSetState(() => _connectionStatus = 'Connecting to call');
            }
            break;
          case ConnectionStateType.connectionStateConnected:
            _joinWatchdog?.cancel();
            _safeSetState(() {
              _localJoined = true;
              _rtcError = null;
              _connectionStatus =
                  _remoteUid == null ? 'Waiting for participant' : 'Connected';
            });
            break;
          case ConnectionStateType.connectionStateReconnecting:
            _safeSetState(() => _connectionStatus = 'Reconnecting…');
            break;
          case ConnectionStateType.connectionStateFailed:
            _safeSetState(() {
              _rtcError = _describeConnectionFailure(reason);
              _connectionStatus = 'Call connection failed';
            });
            break;
          default:
            break;
        }
      },
      onUserJoined: (connection, remoteUid, elapsed) {
        _safeSetState(() {
          _remoteUid ??= remoteUid;
          _remoteVideoOn = true;
          _connectionStatus = 'Connected';
        });
      },
      onUserOffline: (connection, remoteUid, reason) {
        _safeSetState(() {
          if (_remoteUid == remoteUid) _remoteUid = null;
          if (_localJoined) _connectionStatus = 'Waiting for participant';
        });
      },
      onRemoteVideoStateChanged:
          (connection, remoteUid, state, reason, elapsed) {
        if (remoteUid != _remoteUid) return;
        if (state == RemoteVideoState.remoteVideoStateStopped) {
          _safeSetState(() => _remoteVideoOn = false);
        } else if (state == RemoteVideoState.remoteVideoStateDecoding) {
          _safeSetState(() => _remoteVideoOn = true);
        }
      },
      onTokenPrivilegeWillExpire: (connection, token) {
        unawaited(_renewToken());
      },
      onRequestToken: (connection) {
        unawaited(_renewToken());
      },
      onError: (code, message) {
        // Many Agora error callbacks are recoverable; keep them as details and
        // let onConnectionStateChanged decide whether the call actually failed.
        _safeSetState(() {
          _rtcError = message.isEmpty ? 'Agora error: ${code.name}' : message;
        });
      },
    );
    _handler = handler;
    engine.registerEventHandler(handler);

    await engine.setClientRole(role: ClientRoleType.clientRoleBroadcaster);
    await engine.enableAudio();
    await engine.enableVideo();
    if (_cameraDenied) {
      await engine.enableLocalVideo(false);
    } else {
      await engine.startPreview();
    }
    await engine.setEnableSpeakerphone(_speakerOn);

    if (!mounted || _engine != engine) return;
    _safeSetState(() {
      _engineReady = true;
      _loading = false;
      _connectionStatus = 'Connecting to call';
    });

    await engine.joinChannelWithUserAccount(
      token: session.token,
      channelId: session.channelId,
      userAccount: session.uid,
      options: ChannelMediaOptions(
        channelProfile: ChannelProfileType.channelProfileCommunication,
        clientRoleType: ClientRoleType.clientRoleBroadcaster,
        publishMicrophoneTrack: !_micMuted,
        publishCameraTrack: !_camOff,
        autoSubscribeAudio: true,
        autoSubscribeVideo: true,
      ),
    );

    // If Agora never confirms the join, stop showing "Connecting" forever.
    _joinWatchdog?.cancel();
    _joinWatchdog = Timer(const Duration(seconds: 25), () {
      if (!mounted || _localJoined || _ending) return;
      unawaited(_teardownEngine());
      _safeSetState(() {
        _error = _rtcError ??
            'Could not connect to the call. Check your internet connection and retry.';
        _loading = false;
      });
    });
  }

  String _describeConnectionFailure(ConnectionChangedReasonType reason) {
    switch (reason) {
      case ConnectionChangedReasonType.connectionChangedInvalidToken:
      case ConnectionChangedReasonType.connectionChangedTokenExpired:
        return 'The call token was rejected or expired. Tap Retry to get a new one.';
      case ConnectionChangedReasonType.connectionChangedInvalidAppId:
        return 'The video service is not configured correctly (invalid app id).';
      case ConnectionChangedReasonType.connectionChangedJoinFailed:
        return 'Joining the call failed. Check your connection and retry.';
      default:
        return 'Call connection failed (${reason.name}).';
    }
  }

  /// Fetches a fresh token and hands it to the running engine.
  Future<void> _renewToken() async {
    if (_renewingToken || _engine == null) return;
    _renewingToken = true;
    try {
      final fresh =
          await ref.read(apiProvider).createRtcChannel(widget.channelId);
      await _engine?.renewToken(fresh.token);
    } catch (_) {
      // The current token keeps working until it expires; Agora will ask again.
    } finally {
      _renewingToken = false;
    }
  }

  /// Leaves the channel and releases the engine. Runs through a single static
  /// queue so two calls can never fight over Agora's singleton engine.
  Future<void> _teardownEngine(
      {Duration delay = const Duration(milliseconds: 120)}) async {
    final engine = _engine;
    final handler = _handler;
    _engine = null;
    _handler = null;
    _engineReady = false;
    _joinWatchdog?.cancel();
    if (engine == null) {
      await _pendingRelease;
      return;
    }
    // Rebuild without any AgoraVideoView before the engine goes away.
    if (mounted) setState(() {});
    final previous = _pendingRelease;
    final release = () async {
      await previous;
      await Future<void>.delayed(delay);
      try {
        if (handler != null) engine.unregisterEventHandler(handler);
      } catch (_) {}
      try {
        await engine.leaveChannel();
      } catch (_) {}
      try {
        await engine.release();
      } catch (_) {}
    }();
    _pendingRelease = release;
    await release;
  }

  Future<void> _endCall() async {
    if (_ending) return;
    _ending = true;
    _safeSetState(() => _connectionStatus = 'Ending call');
    await _teardownEngine();
    if (mounted) Navigator.of(context).maybePop();
  }

  void _notifyNotReady() {
    if (mounted) showSnack(context, 'The call is still connecting…');
  }

  Future<void> _setMicrophoneMuted(bool muted) async {
    final engine = _engine;
    if (engine == null || !_engineReady) return _notifyNotReady();
    final previous = _micMuted;
    setState(() => _micMuted = muted);
    try {
      await engine.muteLocalAudioStream(muted);
      try {
        await engine.updateChannelMediaOptions(
            ChannelMediaOptions(publishMicrophoneTrack: !muted));
      } catch (_) {}
    } catch (e) {
      _safeSetState(() => _micMuted = previous);
      if (mounted) {
        showSnack(
            context, 'Could not change the microphone: ${friendlyError(e)}',
            error: true);
      }
    }
  }

  Future<void> _setCameraOff(bool off) async {
    final engine = _engine;
    if (engine == null || !_engineReady) return _notifyNotReady();
    final previous = _camOff;

    if (!off && _cameraDenied) {
      final status = await Permission.camera.request();
      if (!status.isGranted) {
        if (mounted) {
          showSnack(
              context, 'Allow camera access in Settings to turn video on.',
              error: true,
              action: SnackBarAction(
                  label: 'Settings', onPressed: () => openAppSettings()));
        }
        return;
      }
      _cameraDenied = false;
    }

    setState(() => _camOff = off);
    try {
      if (off) {
        await engine.muteLocalVideoStream(true);
        await engine.enableLocalVideo(false);
      } else {
        await engine.enableLocalVideo(true);
        await engine.muteLocalVideoStream(false);
        await engine.startPreview();
      }
      try {
        await engine.updateChannelMediaOptions(
            ChannelMediaOptions(publishCameraTrack: !off));
      } catch (_) {}
    } catch (e) {
      _safeSetState(() => _camOff = previous);
      if (mounted) {
        showSnack(context, 'Could not change the camera: ${friendlyError(e)}',
            error: true);
      }
    }
  }

  Future<void> _setSpeakerEnabled(bool enabled) async {
    final engine = _engine;
    if (engine == null || !_engineReady) return _notifyNotReady();
    final previous = _speakerOn;
    setState(() => _speakerOn = enabled);
    try {
      await engine.setEnableSpeakerphone(enabled);
    } catch (e) {
      _safeSetState(() => _speakerOn = previous);
    }
  }

  Future<void> _switchCamera() async {
    final engine = _engine;
    if (engine == null || !_engineReady) return _notifyNotReady();
    if (_camOff) {
      if (mounted) showSnack(context, 'Turn the camera on first.');
      return;
    }
    try {
      await engine.switchCamera();
      _safeSetState(() => _frontCamera = !_frontCamera);
    } catch (e) {
      if (mounted) {
        showSnack(context, 'Could not switch camera: ${friendlyError(e)}',
            error: true);
      }
    }
  }

  String _fmtDuration(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (d.inHours > 0) return '${d.inHours}:$m:$s';
    return '$m:$s';
  }

  String get _inviteUrl => Config.videoCallUrl(widget.channelId);

  Future<void> _copyInvite() async {
    await Clipboard.setData(ClipboardData(text: _inviteUrl));
    if (mounted) {
      unawaited(HapticFeedback.lightImpact());
      showSnack(context, 'Invite link copied to clipboard');
    }
  }

  void _openProfilePage() {
    Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const ProfileRouteScreen()));
  }

  void _openSettingsPage() {
    Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen()));
  }

  Future<void> _openInviteDoctorDialog() async {
    final nameCtrl = TextEditingController(text: 'Dr. Ramesh Rao');
    final phoneCtrl = TextEditingController(text: '+919876543210');
    final emailCtrl = TextEditingController(text: 'doctor@jeevancare.in');

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Palette.surfaceHi,
        title: const Text('Invite Doctor / Contact'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Send an instant Agora Telemedicine room invite link for "${widget.channelId}" over WhatsApp, SMS & Email.',
                style: const TextStyle(
                    color: Palette.textDim, fontSize: 12.5, height: 1.35),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(
                  labelText: 'Doctor / Contact Name *',
                  prefixIcon:
                      Icon(Icons.person_outline_rounded, color: Palette.teal),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: phoneCtrl,
                keyboardType: TextInputType.phone,
                decoration: const InputDecoration(
                  labelText: 'WhatsApp / Mobile Number',
                  hintText: '+919876543210',
                  prefixIcon: Icon(Icons.chat_rounded, color: Palette.green),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: emailCtrl,
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(
                  labelText: 'Email Address',
                  hintText: 'doctor@hospital.org',
                  prefixIcon: Icon(Icons.email_outlined, color: Palette.blue),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child:
                const Text('Cancel', style: TextStyle(color: Palette.textDim)),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 42),
              backgroundColor: Palette.teal,
              foregroundColor: const Color(0xFF042F2A),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(Icons.send_rounded, size: 16),
            label: const Text('Send Invite'),
          ),
        ],
      ),
    );

    final name = nameCtrl.text.trim();
    final phone = phoneCtrl.text.trim();
    final email = emailCtrl.text.trim();
    nameCtrl.dispose();
    phoneCtrl.dispose();
    emailCtrl.dispose();

    if (confirmed != true || !mounted) return;
    if (name.isEmpty) {
      showSnack(context, 'Please enter a recipient name.', error: true);
      return;
    }

    try {
      await ref.read(apiProvider).sendVideoCallInvite(
            roomId: widget.channelId,
            name: name,
            phone: phone.isEmpty ? null : phone,
            email: email.isEmpty ? null : email,
          );
      if (mounted) {
        showSnack(context,
            'Video call invite dispatched to $name via WhatsApp & Email!');
      }
    } catch (e) {
      if (mounted) {
        showSnack(context, 'Could not dispatch video call invite: $e',
            error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final snap = ref.watch(devicesProvider).current;
    final vitals = snap?.vitals ?? const Vitals();

    return Scaffold(
      backgroundColor: Palette.bg,
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFF0A1628),
              Color(0xFF0E1D34),
              Palette.bg,
            ],
          ),
        ),
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
            child: Column(
              children: [
                // ── Top Bar ──────────────────────────────────────────────────────────
                Row(
                  children: [
                    IconButton(
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: const Icon(Icons.arrow_back_rounded,
                          color: Palette.text),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.title,
                            style: const TextStyle(
                              color: Palette.text,
                              fontSize: 17,
                              fontWeight: FontWeight.w800,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Room: ${widget.channelId}',
                            style: const TextStyle(
                              color: Palette.textDim,
                              fontSize: 12,
                              fontFeatures: kTabular,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    Container(
                      constraints: const BoxConstraints(maxWidth: 112),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 6),
                      decoration: BoxDecoration(
                        color: Palette.teal.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                            color: Palette.teal.withValues(alpha: 0.45)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: _remoteUid != null
                                  ? Palette.green
                                  : Palette.amber,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              _connectionStatus,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Palette.teal,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w800),
                            ),
                          ),
                        ],
                      ),
                    ),
                    PopupMenuButton<String>(
                      tooltip: 'Call options',
                      onSelected: (value) {
                        switch (value) {
                          case 'invite':
                            _openInviteDoctorDialog();
                            break;
                          case 'copy':
                            _copyInvite();
                            break;
                          case 'profile':
                            _openProfilePage();
                            break;
                          case 'settings':
                            _openSettingsPage();
                            break;
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(
                            value: 'invite', child: Text('Invite a doctor')),
                        PopupMenuItem(
                            value: 'copy', child: Text('Copy call link')),
                        PopupMenuItem(
                            value: 'profile', child: Text('Open profile')),
                        PopupMenuItem(
                            value: 'settings', child: Text('Open settings')),
                      ],
                    ),
                  ],
                ),

                const SizedBox(height: 10),

                // ── Live Vitals Telemetry Overlay Strip ──────────────────────────────
                GlassCard(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  color: Palette.surfaceHi.withValues(alpha: 0.85),
                  borderColor: Palette.teal.withValues(alpha: 0.35),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      const Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.monitor_heart_rounded,
                            color: Palette.teal, size: 18),
                        SizedBox(width: 6),
                        Text('LIVE TELEMETRY',
                            style: TextStyle(
                                color: Palette.teal,
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 0.4)),
                      ]),
                      _VitalChip(
                        icon: Icons.favorite_rounded,
                        color: Palette.red,
                        label: vitals.heartRate != null
                            ? '${vitals.heartRate} BPM'
                            : '-- BPM',
                      ),
                      _VitalChip(
                        icon: Icons.water_drop_rounded,
                        color: Palette.blue,
                        label: vitals.spo2 != null
                            ? '${vitals.spo2}% SpO₂'
                            : '--% SpO₂',
                      ),
                      _VitalChip(
                        icon: Icons.thermostat_rounded,
                        color: Palette.amber,
                        label: vitals.temperature != null
                            ? '${vitals.temperature!.toStringAsFixed(1)}°C'
                            : '--.-°C',
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 14),

                // ── Main Video / RTC Viewport ────────────────────────────────────────
                Expanded(
                  child: _loading
                      ? GlassCard(
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const CircularProgressIndicator(
                                    color: Palette.teal),
                                const SizedBox(height: 16),
                                Text(
                                  'Negotiating signed Agora 007 RTC token for "${widget.channelId}"…',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                      color: Palette.textDim, fontSize: 14),
                                ),
                              ],
                            ),
                          ),
                        )
                      : _error != null
                          ? _buildErrorState()
                          : _buildActiveViewport(),
                ),

                const SizedBox(height: 16),

                // ── Bottom Call Controls ─────────────────────────────────────────────
                GlassCard(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  color: Palette.surface,
                  child: Wrap(
                    alignment: WrapAlignment.spaceEvenly,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      _ControlBtn(
                        icon: _micMuted
                            ? Icons.mic_off_rounded
                            : Icons.mic_rounded,
                        label: _micMuted ? 'Unmute' : 'Mute',
                        active: !_micMuted,
                        onTap: () => _setMicrophoneMuted(!_micMuted),
                      ),
                      _ControlBtn(
                        icon: _camOff
                            ? Icons.videocam_off_rounded
                            : Icons.videocam_rounded,
                        label: _camOff ? 'Cam Off' : 'Camera',
                        active: !_camOff,
                        onTap: () => _setCameraOff(!_camOff),
                      ),
                      _ControlBtn(
                        icon: _speakerOn
                            ? Icons.volume_up_rounded
                            : Icons.hearing_rounded,
                        label: _speakerOn ? 'Speaker' : 'Earpiece',
                        active: _speakerOn,
                        onTap: () => _setSpeakerEnabled(!_speakerOn),
                      ),
                      _ControlBtn(
                        icon: Icons.cameraswitch_rounded,
                        label: _frontCamera ? 'Front' : 'Rear',
                        active: true,
                        onTap: _switchCamera,
                      ),
                      _ControlBtn(
                        icon: Icons.call_end_rounded,
                        label: 'End Call',
                        danger: true,
                        onTap: _endCall,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // Cached controllers: creating a new VideoViewController on every rebuild makes
  // AgoraVideoView tear down and recreate its native view (flicker / crashes).
  VideoViewController? _localCtl;
  RtcEngine? _localCtlEngine;
  VideoViewController? _remoteCtl;
  RtcEngine? _remoteCtlEngine;
  int? _remoteCtlUid;

  VideoViewController _localController(RtcEngine engine) {
    if (_localCtl == null || _localCtlEngine != engine) {
      _localCtl = VideoViewController(
        rtcEngine: engine,
        canvas: const VideoCanvas(uid: 0),
      );
      _localCtlEngine = engine;
    }
    return _localCtl!;
  }

  VideoViewController _remoteController(
      RtcEngine engine, int uid, String channelId) {
    if (_remoteCtl == null ||
        _remoteCtlEngine != engine ||
        _remoteCtlUid != uid) {
      _remoteCtl = VideoViewController.remote(
        rtcEngine: engine,
        canvas: VideoCanvas(uid: uid),
        connection: RtcConnection(channelId: channelId),
      );
      _remoteCtlEngine = engine;
      _remoteCtlUid = uid;
    }
    return _remoteCtl!;
  }

  Widget _buildActiveViewport() {
    final session = _session!;
    final engine = _engineReady ? _engine : null;
    final remoteUid = _remoteUid;
    final showRemoteVideo =
        engine != null && remoteUid != null && _remoteVideoOn;
    final showLocalVideo = engine != null && !_camOff;
    if (!showRemoteVideo) _remoteCtl = null;
    if (!showLocalVideo) _localCtl = null;

    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (showRemoteVideo)
            AgoraVideoView(
              key: ValueKey('remote-$remoteUid'),
              controller:
                  _remoteController(engine, remoteUid, session.channelId),
            )
          else
            Container(
              color: const Color(0xFF0D1729),
              alignment: Alignment.center,
              padding: const EdgeInsets.all(28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    remoteUid != null
                        ? Icons.videocam_off_rounded
                        : (_localJoined
                            ? Icons.medical_services_rounded
                            : Icons.wifi_calling_3_rounded),
                    color: Palette.teal,
                    size: 54,
                  ),
                  const SizedBox(height: 14),
                  Text(
                    remoteUid != null
                        ? 'Participant camera is off'
                        : (_localJoined
                            ? 'You are in the call'
                            : _connectionStatus),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Palette.text,
                        fontSize: 19,
                        fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 7),
                  Text(
                    remoteUid != null
                        ? 'You can still hear them.'
                        : (_rtcError ??
                            'Waiting for a doctor or caregiver to join room ${session.channelId}.'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Palette.textDim, fontSize: 13, height: 1.4),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Call time ${_fmtDuration(_elapsed)}',
                    style: const TextStyle(
                        color: Palette.teal,
                        fontSize: 12,
                        fontFeatures: kTabular),
                  ),
                ],
              ),
            ),
          if (engine != null)
            Positioned(
              top: 14,
              right: 14,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Container(
                  width: 112,
                  height: 154,
                  color: Palette.surfaceHi,
                  child: !showLocalVideo
                      ? const Center(
                          child: Icon(Icons.videocam_off_rounded,
                              color: Palette.textDim, size: 28))
                      : AgoraVideoView(
                          key: const ValueKey('local-preview'),
                          controller: _localController(engine),
                        ),
                ),
              ),
            ),
          Positioned(
            left: 12,
            bottom: 12,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                _remoteUid != null
                    ? 'Connected • ${_fmtDuration(_elapsed)}'
                    : _connectionStatus,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w700),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorState() {
    return GlassCard(
      padding: const EdgeInsets.all(22),
      borderColor: Palette.amber.withValues(alpha: 0.45),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              color: Palette.amber.withValues(alpha: 0.14),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.videocam_off_rounded,
                color: Palette.amber, size: 32),
          ),
          const SizedBox(height: 14),
          const Text(
            'Could not start the video call',
            textAlign: TextAlign.center,
            style: TextStyle(
                color: Palette.text, fontSize: 18, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 8),
          Text(
            _error ?? 'Something went wrong while connecting. Please retry.',
            textAlign: TextAlign.center,
            style: const TextStyle(
                color: Palette.textDim, fontSize: 13, height: 1.4),
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Palette.text,
                    side: const BorderSide(color: Palette.outline),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                  ),
                  onPressed: _copyInvite,
                  icon: const Icon(Icons.share_rounded,
                      size: 18, color: Palette.teal),
                  label: const Text('Copy Room Link'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 46),
                    backgroundColor: Palette.teal,
                    foregroundColor: const Color(0xFF042F2A),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                  ),
                  onPressed: _joinChannel,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('Retry Token'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _VitalChip extends StatelessWidget {
  const _VitalChip(
      {required this.icon, required this.color, required this.label});
  final IconData icon;
  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: color, size: 14),
        const SizedBox(width: 4),
        Text(
          label,
          style: const TextStyle(
            color: Palette.text,
            fontSize: 12,
            fontWeight: FontWeight.w700,
            fontFeatures: kTabular,
          ),
        ),
      ],
    );
  }
}

class _ControlBtn extends StatelessWidget {
  const _ControlBtn({
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = true,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool active;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final bg = danger
        ? Palette.red
        : active
            ? Palette.surfaceHi
            : Palette.red.withValues(alpha: 0.18);
    final fg = danger
        ? Colors.white
        : active
            ? Palette.text
            : Palette.red;

    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: bg,
                shape: BoxShape.circle,
                border: Border.all(
                  color: danger
                      ? Palette.red
                      : (active
                          ? Palette.outline
                          : Palette.red.withValues(alpha: 0.45)),
                ),
              ),
              child: Icon(icon, color: fg, size: 22),
            ),
            const SizedBox(height: 5),
            Text(
              label,
              style: TextStyle(
                color: danger ? Palette.red : Palette.textDim,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
// Jeevan sync: 2026-11-13
