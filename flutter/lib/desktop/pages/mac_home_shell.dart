import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart' show renameDialog;
import 'package:flutter_hbb/common/widgets/peer_tab_page.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/connection_page.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

class MacHomeShell extends StatefulWidget {
  const MacHomeShell({
    super.key,
    required this.serviceStopped,
    required this.notices,
  });

  final RxBool serviceStopped;
  final Widget notices;

  @override
  State<MacHomeShell> createState() => _MacHomeShellState();
}

enum _Section { device, all, assist, favorites }

enum _PeerMenu { rename, favorite, copy, remove, relay, theme, settings }

enum _LaunchAction {
  desktop('进入桌面', Icons.desktop_windows),
  file('文件传输', Icons.folder_open),
  terminal('终端', Icons.terminal),
  tunnel('端口映射', Icons.swap_horiz);

  const _LaunchAction(this.label, this.icon);

  final String label;
  final IconData icon;
}

class _QuickLaunch {
  const _QuickLaunch(this.title, this.subtitle, this.peerId, this.action);

  final String title;
  final String subtitle;
  final String peerId;
  final _LaunchAction action;

  static Iterable<_QuickLaunch> decode(String value) sync* {
    if (value.isEmpty) return;
    final Object? decoded = jsonDecode(value);
    if (decoded is! List) return;
    for (final entry in decoded) {
      if (entry is! Map) continue;
      final title = entry['title'];
      final subtitle = entry['subtitle'];
      final peerId = entry['peerId'];
      final actionType = entry['actionType'];
      if (title is! String ||
          title.trim().isEmpty ||
          subtitle is! String ||
          peerId is! String ||
          peerId.trim().isEmpty) {
        continue;
      }
      for (final action in _LaunchAction.values) {
        if (actionType == action.name) {
          yield _QuickLaunch(title, subtitle, peerId, action);
          break;
        }
      }
    }
  }

  Map<String, String> toJson() => {
        'title': title,
        'subtitle': subtitle,
        'peerId': peerId,
        'actionType': action.name,
      };
}

String _peerName(Peer peer) => peer.alias.isNotEmpty
    ? peer.alias
    : (peer.hostname.isNotEmpty ? peer.hostname : peer.id);

class _MacHomeShellState extends State<MacHomeShell> with WindowListener {
  static const _quickLaunchKey = 'mac-ui-quick-launch';
  static const _onlineEvent = 'callback_query_onlines';
  static const _onlineListener = 'mac_home_shell';
  final _recent = gFFI.recentPeersModel;
  final _favorites = gFFI.favoritePeersModel;
  final _remoteId = TextEditingController();
  final _online = <String, bool>{};
  List<_QuickLaunch> _quickLaunch = [];
  _Section? _section;
  String? _selectedId;
  bool _devicesOpen = true;
  bool _assistOpen = true;
  bool _minimized = false;
  bool _launchPending = false;
  bool _savingPins = false;
  bool _changingPeer = false;
  Timer? _onlineTimer;
  Timer? _queryDebounce;

  Map<String, Peer> get _knownPeers {
    final peers = <String, Peer>{};
    for (final peer in _recent.peers.followedBy(_favorites.peers)) {
      if (peer.id.isNotEmpty) peers.putIfAbsent(peer.id, () => peer);
    }
    return peers;
  }

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    _recent.addListener(_recentChanged);
    _favorites.addListener(_favoritesChanged);
    platformFFI.registerEventHandler(_onlineEvent, _onlineListener,
        (event) async {
      var changed = false;
      final known = _knownPeers;
      const states = {'onlines': true, 'offlines': false};
      for (final status in states.entries) {
        final ids = event[status.key];
        if (ids is! String) continue;
        for (final id in ids.split(',')) {
          if (known.containsKey(id) && _online[id] != status.value) {
            _online[id] = status.value;
            changed = true;
          }
        }
      }
      if (changed && mounted) setState(() {});
    });
    try {
      _quickLaunch = _QuickLaunch.decode(
        bind.mainGetLocalOption(key: _quickLaunchKey),
      ).toList();
    } on FormatException {
      debugPrint('Invalid macOS quick-launch configuration.');
    }
    bind.mainLoadRecentPeers();
    bind.mainLoadFavPeers();
    final known = _knownPeers;
    if (known.isNotEmpty) _selectedId = known.keys.first;
    _scheduleOnlineQuery();
    _onlineTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (!_minimized && stateGlobal.isFocused.value) _queryOnline();
    });
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    _recent.removeListener(_recentChanged);
    _favorites.removeListener(_favoritesChanged);
    platformFFI.unregisterEventHandler(_onlineEvent, _onlineListener);
    _onlineTimer?.cancel();
    _queryDebounce?.cancel();
    _remoteId.dispose();
    super.dispose();
  }

  @override
  void onWindowEvent(String eventName) {
    super.onWindowEvent(eventName);
    if (eventName == 'minimize') {
      _minimized = true;
    } else if (eventName == 'maximize' || eventName == 'restore') {
      if (_minimized && isWindows) Get.forceAppUpdate();
      _minimized = false;
      _scheduleOnlineQuery();
    }
  }

  @override
  void onWindowEnterFullScreen() {
    stateGlobal.resizeEdgeSize.value = 0;
  }

  @override
  void onWindowLeaveFullScreen() {
    stateGlobal.resizeEdgeSize.value = stateGlobal.isMaximized.isTrue
        ? kMaximizeEdgeSize
        : windowResizeEdgeSize;
  }

  @override
  void onWindowClose() {
    super.onWindowClose();
    bind.mainOnMainWindowClose();
  }

  @override
  void onWindowFocus() {
    _scheduleOnlineQuery();
  }

  void _recentChanged() {
    if (_recent.event == UpdateEvent.load) _refreshPeers();
  }

  void _favoritesChanged() {
    if (_favorites.event == UpdateEvent.load) _refreshPeers();
  }

  void _refreshPeers() {
    final known = _knownPeers;
    setState(() {
      _online.removeWhere((id, _) => !known.containsKey(id));
      if ((_section == null || _section == _Section.device) &&
          !known.containsKey(_selectedId)) {
        _selectedId = known.isEmpty ? null : known.keys.first;
        if (_selectedId == null) _section = null;
      }
    });
    _scheduleOnlineQuery();
  }

  void _scheduleOnlineQuery() {
    _queryDebounce?.cancel();
    _queryDebounce = Timer(const Duration(milliseconds: 300), _queryOnline);
  }

  void _queryOnline() {
    if (_minimized) return;
    final ids = _knownPeers.keys.toList();
    if (ids.isNotEmpty) bind.queryOnlines(ids: ids);
  }

  void _select(_Section section, {String? peerId}) {
    setState(() {
      _section = section;
      _selectedId = peerId;
    });
  }

  Future<void> _launch(String peerId, _LaunchAction action,
      {bool forceRelay = false, bool viewOnly = false}) async {
    final id = trimID(peerId);
    if (id.isEmpty || _launchPending) return;
    setState(() => _launchPending = true);
    try {
      if (viewOnly) {
        final relayId = await bind.mainHandleRelayId(id: id);
        await rustDeskWinManager.newRemoteDesktop(
          relayId,
          forceRelay: relayId != id,
          startViewOnly: true,
        );
      } else {
        await connect(
          context,
          id,
          isFileTransfer: action == _LaunchAction.file,
          isTerminal: action == _LaunchAction.terminal,
          isTcpTunneling: action == _LaunchAction.tunnel,
          forceRelay: forceRelay,
        );
      }
    } catch (error) {
      debugPrint('Failed to open a macOS home connection: ${error.runtimeType}');
      if (mounted) showToast('无法打开连接');
    } finally {
      if (mounted) setState(() => _launchPending = false);
    }
  }

  Future<void> _copy(String value) async {
    if (value.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) showToast(translate('Copied'));
  }

  Future<void> _toggleTheme() async {
    await MyTheme.changeDarkMode(
      _isDark(context) ? ThemeMode.light : ThemeMode.dark,
    );
  }

  Future<void> _savePins(List<_QuickLaunch> pins) async {
    if (_savingPins) return;
    setState(() => _savingPins = true);
    try {
      final value = jsonEncode(pins);
      await bind.mainSetLocalOption(
        key: _quickLaunchKey,
        value: value,
      );
      if (bind.mainGetLocalOption(key: _quickLaunchKey) != value) {
        throw StateError('Quick-launch option could not be saved');
      }
      if (mounted) setState(() => _quickLaunch = pins);
    } catch (error) {
      debugPrint('Failed to save quick launches: ${error.runtimeType}');
      if (mounted) showToast('无法保存快速启动');
    } finally {
      if (mounted) setState(() => _savingPins = false);
    }
  }

  Future<void> _addPin(Peer peer) async {
    final pin = await showDialog<_QuickLaunch>(
      context: context,
      builder: (_) => _QuickLaunchDialog(peer: peer),
    );
    if (mounted && pin != null) await _savePins([..._quickLaunch, pin]);
  }

  void _reloadPeerLists() {
    bind.mainLoadRecentPeers();
    bind.mainLoadFavPeers();
  }

  Future<void> _changePeer(Future<void> Function() change) async {
    if (_changingPeer) return;
    setState(() => _changingPeer = true);
    try {
      await change();
      _reloadPeerLists();
    } catch (error) {
      debugPrint('Failed to update saved peer: ${error.runtimeType}');
      if (mounted) showToast('无法更新设备记录');
    } finally {
      if (mounted) setState(() => _changingPeer = false);
    }
  }

  Future<void> _runPeerMenu(Peer peer, _PeerMenu action) async {
    switch (action) {
      case _PeerMenu.rename:
        final oldAlias = await bind.mainGetPeerOption(id: peer.id, key: 'alias');
        if (!mounted) return;
        renameDialog(
          oldName: oldAlias,
          onSubmit: (name) async {
            if (name != oldAlias) {
              await _changePeer(() async {
                await bind.mainSetPeerAlias(id: peer.id, alias: name);
              });
            }
          },
        );
        break;
      case _PeerMenu.favorite:
        await _changePeer(() async {
          final favorites = (await bind.mainGetFav()).toList();
          if (!favorites.remove(peer.id)) favorites.add(peer.id);
          await bind.mainStoreFav(favs: favorites);
        });
        break;
      case _PeerMenu.copy:
        await _copy(peer.id);
        break;
      case _PeerMenu.remove:
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('移除记录'),
            content: Text('移除 ${_peerName(peer)} 的本地连接记录？'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('移除', style: TextStyle(color: Colors.red)),
              ),
            ],
          ),
        );
        if (mounted && confirmed == true) {
          await _changePeer(() async {
            await bind.mainRemovePeer(id: peer.id);
          });
        }
        break;
      case _PeerMenu.relay:
        await _launch(peer.id, _LaunchAction.desktop, forceRelay: true);
        break;
      case _PeerMenu.theme:
        await _toggleTheme();
        break;
      case _PeerMenu.settings:
        DesktopTabPage.onAddSetting();
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final known = _knownPeers;
    final selected = known[_selectedId];
    final section =
        _section ?? (selected == null ? _Section.assist : _Section.device);
    final body = switch (section) {
      _Section.device => selected == null ? _assist() : _device(selected),
      _Section.all => const PeerTabPage(),
      _Section.assist => _assist(),
      _Section.favorites => _favoritesPage(),
    };
    final dark = _isDark(context);
    return Material(
      color: dark ? MyTheme.macDarkBackground : Colors.white,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 620;
          return Row(
            children: [
              _sidebar(known.values, section, selected, compact ? 152 : 224),
              Expanded(
                child: Column(
                  children: [
                    _utilityBar(compact: compact),
                    Expanded(
                      child: section == _Section.all
                          ? Column(
                              children: [widget.notices, Expanded(child: body)],
                            )
                          : SingleChildScrollView(
                              key: PageStorageKey<_Section>(section),
                              padding: EdgeInsets.fromLTRB(
                                  compact ? 12 : 20, 16, compact ? 12 : 20, 20),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [widget.notices, body],
                              ),
                            ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _sidebar(
      Iterable<Peer> peers, _Section section, Peer? selected, double width) {
    final dark = _isDark(context);
    return Container(
      width: width,
      decoration: BoxDecoration(
        color: dark ? MyTheme.macDarkSidebar : MyTheme.grayBg,
        border: Border(right: BorderSide(color: _hairline(context), width: 0.5)),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 12, 8),
            child: Row(
              children: [
                _badge(const Text('R',
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
                    filled: true),
                const SizedBox(width: 8),
                const Text('极速远程',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
                const Spacer(),
                Obx(() {
                  final stopped = widget.serviceStopped.value;
                  final status = stateGlobal.svcStatus.value;
                  final color = stopped || status == SvcStatus.notReady
                      ? Colors.grey
                      : (status == SvcStatus.ready ? _onlineGreen : Colors.orange);
                  final label = stopped
                      ? translate('Service is not running')
                      : switch (status) {
                          SvcStatus.ready => translate('Ready'),
                          SvcStatus.connecting => translate('connecting_status'),
                          SvcStatus.notReady => translate('not_ready_status'),
                        };
                  return Tooltip(message: label, child: _dot(color));
                }),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(10, 4, 10, 12),
              children: [
                _group('我的设备', Icons.desktop_windows, _devicesOpen,
                    () => setState(() => _devicesOpen = !_devicesOpen)),
                if (_devicesOpen) ...[
                  for (final peer in peers)
                    _navRow(
                      _peerName(peer),
                      _peerBadge(peer),
                      active: section == _Section.device && selected?.id == peer.id,
                      dot: _online[peer.id] == true ? _onlineGreen : Colors.grey,
                      onTap: () => _select(_Section.device, peerId: peer.id),
                    ),
                  _navRow('全部设备', _navBadge(Icons.apps),
                      active: section == _Section.all,
                      onTap: () => _select(_Section.all)),
                ],
                const SizedBox(height: 12),
                _group('远程协助', Icons.link, _assistOpen,
                    () => setState(() => _assistOpen = !_assistOpen)),
                if (_assistOpen) ...[
                  _navRow('开始协助', _navBadge(Icons.link),
                      active: section == _Section.assist,
                      onTap: () => _select(_Section.assist)),
                  _navRow('收藏设备', _navBadge(Icons.star_outline),
                      active: section == _Section.favorites,
                      onTap: () => _select(_Section.favorites)),
                ],
              ],
            ),
          ),
          if (!bind.isDisableSettings())
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
              child: Column(
                children: [
                  Divider(height: 9, thickness: 0.5, color: _hairline(context)),
                  _navRow('设置', _navBadge(Icons.settings),
                      onTap: DesktopTabPage.onAddSetting),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _group(String label, IconData icon, bool open, VoidCallback toggle) {
    final color = _muted(context);
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: toggle,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 7),
            Expanded(child: Text(label, style: TextStyle(fontSize: 12, color: color))),
            Icon(open ? Icons.expand_more : Icons.chevron_right,
                size: 14, color: color),
          ],
        ),
      ),
    );
  }

  Widget _navRow(String label, Widget icon,
      {required VoidCallback onTap, bool active = false, Color? dot}) {
    final dark = _isDark(context);
    final radius = BorderRadius.circular(10);
    return Semantics(
      selected: active,
      child: Material(
        color: active
            ? (dark ? const Color(0x1CFFFFFF) : const Color(0x10000000))
            : Colors.transparent,
        borderRadius: radius,
        child: InkWell(
          borderRadius: radius,
          onTap: onTap,
          child: Stack(
            alignment: Alignment.centerLeft,
            children: [
              if (active)
                Positioned(
                  left: 2,
                  child: Container(
                    width: 3,
                    height: 16,
                    decoration: BoxDecoration(
                      color: MyTheme.accent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Row(
                  children: [
                    if (dot != null) _dot(dot) else const SizedBox(width: 6),
                    const SizedBox(width: 7),
                    icon,
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        label,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _utilityBar({required bool compact}) {
    final outgoingOnly = bind.isOutgoingOnly();
    final dark = _isDark(context);
    void showLocalId() {
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('本机设备码'),
          content: _LocalAccess(onCopy: _copy),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('完成'),
            ),
          ],
        ),
      );
    }

    return Container(
      constraints: const BoxConstraints(minHeight: 48),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: _hairline(context), width: 0.5)),
      ),
      child: Row(
        children: [
          const Expanded(child: OnlineStatusWidget(compact: true)),
          IconButton(
            tooltip: dark ? '切换浅色模式' : '切换深色模式',
            icon: Icon(dark ? Icons.light_mode : Icons.dark_mode, size: 18),
            onPressed: _toggleTheme,
          ),
          if (!outgoingOnly && compact)
            IconButton(
              tooltip: '本机设备码',
              icon: const Icon(Icons.badge_outlined, size: 17),
              onPressed: showLocalId,
            )
          else if (!outgoingOnly)
            TextButton.icon(
              icon: const Icon(Icons.badge_outlined, size: 17),
              label: const Text('本机设备码'),
              onPressed: showLocalId,
            ),
        ],
      ),
    );
  }

  Widget _device(Peer peer) {
    final online = _online[peer.id];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: _isDark(context)
                    ? const Color(0x22FFFFFF)
                    : const Color(0xFF1D1D1F),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Row(
                children: [
                  _dot(online == true ? _onlineGreen : Colors.grey),
                  const SizedBox(width: 5),
                  Text(
                    online == null ? '已保存' : (online ? '在线' : '离线'),
                    style: const TextStyle(color: Colors.white, fontSize: 11),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                _peerName(peer),
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
              ),
            ),
            _peerMenu(peer),
          ],
        ),
        const SizedBox(height: 12),
        _hero(peer),
        const SizedBox(height: 24),
        _quickLaunchSection(peer),
      ],
    );
  }

  Widget _peerMenu(Peer peer, {bool more = false}) {
    final actions = <_PeerMenu, String>{
      if (more) _PeerMenu.relay: '强制中继连接',
      _PeerMenu.rename: '重命名别名',
      if (!more)
        _PeerMenu.favorite:
            _favorites.peers.any((p) => p.id == peer.id) ? '取消收藏' : '收藏',
      _PeerMenu.copy: '复制设备码',
      if (_recent.peers.any((p) => p.id == peer.id)) _PeerMenu.remove: '移除记录',
      if (more) _PeerMenu.theme: '切换深浅主题',
      if (!more && !bind.isDisableSettings()) _PeerMenu.settings: '打开设置',
    };
    return PopupMenuButton<_PeerMenu>(
      tooltip: more ? '更多连接操作' : '设备操作',
      enabled: !_changingPeer && !_launchPending,
      icon: more ? null : const Icon(Icons.more_horiz, size: 20),
      onSelected: (action) => _runPeerMenu(peer, action),
      itemBuilder: (_) => [
        for (final entry in actions.entries)
          PopupMenuItem(value: entry.key, child: Text(entry.value)),
      ],
      child: more ? const _ActionLabel(Icons.apps, '更多') : null,
    );
  }

  Widget _hero(Peer peer) {
    final apple = peer.platform == kPeerPlatformMacOS;
    final radius = BorderRadius.circular(16);
    final border = _hairline(context);
    final dark = _isDark(context);
    final actions = <(IconData, String, VoidCallback)>[
      (_LaunchAction.file.icon, _LaunchAction.file.label,
          () => _launch(peer.id, _LaunchAction.file)),
      (Icons.visibility, '观看模式',
          () => _launch(peer.id, _LaunchAction.desktop, viewOnly: true)),
      (_LaunchAction.terminal.icon, _LaunchAction.terminal.label,
          () => _launch(peer.id, _LaunchAction.terminal)),
      (_LaunchAction.tunnel.icon, _LaunchAction.tunnel.label,
          () => _launch(peer.id, _LaunchAction.tunnel)),
    ];
    return Container(
      foregroundDecoration: BoxDecoration(
        border: Border.all(color: border, width: 0.5),
        borderRadius: radius,
      ),
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(dark ? 0.34 : 0.10),
            blurRadius: 24,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Material(
        color: _surface(context),
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            Ink(
              height: 220,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: apple
                      ? const [Color(0xFF565DE1), Color(0xFF374596), Color(0xFF272553)]
                      : const [Color(0xFF0095FF), Color(0xFF0072E5), Color(0xFF0047AB)],
                ),
              ),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: RadialGradient(
                        center: const Alignment(-0.65, 0.45),
                        radius: 0.78,
                        colors: [
                          const Color(0xFF77DBFF).withOpacity(0.48),
                          Colors.transparent,
                        ],
                      ),
                    ),
                  ),
                  Positioned(
                    right: 30,
                    top: 28,
                    child: Opacity(
                      opacity: 0.19,
                      child: _platformImage(peer, 150),
                    ),
                  ),
                  Center(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(24),
                      child: BackdropFilter(
                        filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.19),
                            border: Border.all(color: Colors.white38, width: 0.5),
                            borderRadius: BorderRadius.circular(24),
                          ),
                          child: const Text('进入桌面  →',
                              style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
                        ),
                      ),
                    ),
                  ),
                  Semantics(
                    button: true,
                    label: '进入桌面',
                    child: Material(
                      color: Colors.transparent,
                      child: InkWell(
                        onTap: _launchPending ? null : () => _launch(peer.id, _LaunchAction.desktop),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: border, width: 0.5)),
              ),
              child: Row(
                children: [
                  for (final (icon, label, run) in actions) ...[
                    Expanded(
                      child: InkWell(
                        onTap: _launchPending ? null : run,
                        child: _ActionLabel(icon, label),
                      ),
                    ),
                    SizedBox(width: 0.5, height: 31, child: ColoredBox(color: border)),
                  ],
                  Expanded(child: _peerMenu(peer, more: true)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _quickLaunchSection(Peer? peer) {
    final surface = _surface(context);
    final border = _hairline(context);
    final radius = BorderRadius.circular(12);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('快速启动', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final pin in _quickLaunch)
              SizedBox(
                width: 184,
                height: 112,
                child: Material(
                  color: surface,
                  shape: RoundedRectangleBorder(
                    borderRadius: radius,
                    side: BorderSide(color: border, width: 0.5),
                  ),
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: InkWell(
                          borderRadius: radius,
                          onTap: _launchPending ? null : () => _launch(pin.peerId, pin.action),
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _navBadge(pin.action.icon),
                                const Spacer(),
                                Text(
                                  pin.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 12, fontWeight: FontWeight.w600),
                                ),
                                Text(
                                  pin.subtitle.isEmpty ? pin.action.label : pin.subtitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11, color: _muted(context)),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        right: 0,
                        top: 0,
                        child: IconButton(
                          tooltip: '取消固定',
                          icon: const Icon(Icons.close, size: 14),
                          onPressed: _savingPins
                              ? null
                              : () {
                                  final pins = _quickLaunch.toList()..remove(pin);
                                  _savePins(pins);
                                },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (peer != null)
              CustomPaint(
                foregroundPainter: _DashedOutline(border),
                child: SizedBox(
                  width: 150,
                  height: 112,
                  child: TextButton(
                    onPressed: _savingPins ? null : () => _addPin(peer),
                    style: TextButton.styleFrom(
                      backgroundColor: _isDark(context)
                          ? const Color(0x08FFFFFF)
                          : const Color(0xFFFAFAFC),
                      shape: RoundedRectangleBorder(borderRadius: radius),
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        CircleAvatar(
                          radius: 16,
                          backgroundColor: MyTheme.accent.withOpacity(0.12),
                          child: const Icon(
                            Icons.add,
                            size: 17,
                            color: MyTheme.accent,
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Text('添加'),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _assist() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('开始协助', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
        const SizedBox(height: 14),
        _card(
          context,
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _remoteId,
                  autocorrect: false,
                  enableSuggestions: false,
                  inputFormatters: [IDTextInputFormatter()],
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    labelText: '远程设备码',
                    isDense: true,
                  ),
                  onSubmitted: (id) => _launch(id, _LaunchAction.desktop),
                ).workaroundFreezeLinuxMint(),
              ),
              const SizedBox(width: 10),
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: _remoteId,
                builder: (_, value, __) => ElevatedButton(
                  onPressed: _launchPending || value.text.trim().isEmpty
                      ? null
                      : () => _launch(value.text, _LaunchAction.desktop),
                  child: const Text('连接'),
                ),
              ),
            ],
          ),
        ),
        if (!bind.isOutgoingOnly()) ...[
          const SizedBox(height: 14),
          _card(context, _LocalAccess(onCopy: _copy, showHeading: true)),
        ],
        if (_quickLaunch.isNotEmpty) ...[
          const SizedBox(height: 24),
          _quickLaunchSection(null),
        ],
      ],
    );
  }

  Widget _favoritesPage() {
    final favorites = _favorites.peers;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('收藏设备', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
        const SizedBox(height: 14),
        if (favorites.isEmpty)
          _card(context, const Text('暂无收藏设备'))
        else
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final peer in favorites)
                SizedBox(
                  width: 228,
                  child: Material(
                    color: _surface(context),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: BorderSide(color: _hairline(context), width: 0.5),
                    ),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () => _select(_Section.device, peerId: peer.id),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(
                          children: [
                            _peerBadge(peer),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(_peerName(peer), overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontWeight: FontWeight.w600)),
                                  Text(formatID(peer.id), overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 11, color: _muted(context))),
                                ],
                              ),
                            ),
                            const SizedBox(width: 6),
                            _dot(_online[peer.id] == true ? _onlineGreen : Colors.grey),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

class _LocalAccess extends StatelessWidget {
  const _LocalAccess({required this.onCopy, this.showHeading = false});

  final Future<void> Function(String) onCopy;
  final bool showHeading;

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider.value(
      value: gFFI.serverModel,
      child: Consumer<ServerModel>(
        builder: (context, model, _) {
          final passwordEnabled = model.approveMode != 'click';
          final showTemporary =
              passwordEnabled && model.verificationMethod != kUsePermanentPassword;
          final showPermanent =
              passwordEnabled && model.verificationMethod != kUseTemporaryPassword;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (showHeading)
                const Text('本机设备码',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: model.serverId,
                builder: (_, value, __) => Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: SelectableText(
                        value.text,
                        style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600),
                      ),
                    ),
                    IconButton(
                      tooltip: '复制设备码',
                      icon: const Icon(Icons.content_copy, size: 16),
                      onPressed: value.text.isEmpty ? null : () => onCopy(value.text),
                    ),
                  ],
                ),
              ),
              if (showTemporary)
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: model.serverPasswd,
                  builder: (_, value, __) => Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(child: SelectableText('一次性密码  ${value.text}')),
                      IconButton(
                        tooltip: '刷新密码',
                        icon: const Icon(Icons.refresh, size: 18),
                        onPressed: value.text == '-'
                            ? null
                            : () async {
                                await bind.mainUpdateTemporaryPassword();
                                await model.updatePasswordModel();
                              },
                      ),
                    ],
                  ),
                ),
              if (showPermanent)
                FutureBuilder<String>(
                  future: bind.mainGetCommon(key: 'permanent-password-set'),
                  builder: (context, status) {
                    final label = status.hasError
                        ? '状态不可用'
                        : switch (status.data) {
                            'true' => '已设置 · ••••••••',
                            null => '正在读取',
                            _ => '未设置',
                          };
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(child: Text('永久密码  $label')),
                        if (!bind.isDisableSettings())
                          IconButton(
                            tooltip: '密码设置',
                            icon: const Icon(Icons.settings, size: 17),
                            onPressed: () {
                              if (!showHeading) Navigator.pop(context);
                              DesktopTabPage.onAddSetting(
                                  initialPage: SettingsTabKey.safety);
                            },
                          ),
                      ],
                    );
                  },
                ),
            ],
          );
        },
      ),
    );
  }
}

class _QuickLaunchDialog extends StatefulWidget {
  const _QuickLaunchDialog({required this.peer});

  final Peer peer;

  @override
  State<_QuickLaunchDialog> createState() => _QuickLaunchDialogState();
}

class _QuickLaunchDialogState extends State<_QuickLaunchDialog> {
  final _form = GlobalKey<FormState>();
  final _title = TextEditingController();
  final _subtitle = TextEditingController();
  _LaunchAction _action = _LaunchAction.desktop;

  @override
  void initState() {
    super.initState();
    _title.text = _peerName(widget.peer);
  }

  @override
  void dispose() {
    _title.dispose();
    _subtitle.dispose();
    super.dispose();
  }

  void _submit() {
    if (_form.currentState?.validate() != true) return;
    Navigator.pop(
      context,
      _QuickLaunch(_title.text.trim(), _subtitle.text.trim(), widget.peer.id, _action),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('添加快速启动'),
      content: SizedBox(
        width: 340,
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(formatID(widget.peer.id), style: TextStyle(color: _muted(context))),
              TextFormField(
                controller: _title,
                autofocus: true,
                maxLength: 64,
                decoration: const InputDecoration(labelText: '名称', counterText: ''),
                validator: (value) => value == null || value.trim().isEmpty ? '请输入名称' : null,
                onFieldSubmitted: (_) => _submit(),
              ).workaroundFreezeLinuxMint(),
              TextField(
                controller: _subtitle,
                maxLength: 80,
                decoration: const InputDecoration(labelText: '副标题', counterText: ''),
                onSubmitted: (_) => _submit(),
              ).workaroundFreezeLinuxMint(),
              const SizedBox(height: 10),
              DropdownButton<_LaunchAction>(
                isExpanded: true,
                value: _action,
                onChanged: (value) {
                  if (value != null) setState(() => _action = value);
                },
                items: [
                  for (final action in _LaunchAction.values)
                    DropdownMenuItem(value: action, child: Text(action.label)),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        ElevatedButton(onPressed: _submit, child: const Text('添加')),
      ],
    );
  }
}

class _ActionLabel extends StatelessWidget {
  const _ActionLabel(this.icon, this.label);

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final text = Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
    );
    return SizedBox(
      height: 54,
      width: double.infinity,
      child: LayoutBuilder(
        builder: (_, constraints) => constraints.maxWidth >= 78
            ? Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: 17),
                  const SizedBox(width: 5),
                  Flexible(child: text),
                ],
              )
            : Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: 17),
                  const SizedBox(height: 3),
                  text,
                ],
              ),
      ),
    );
  }
}

class _DashedOutline extends CustomPainter {
  const _DashedOutline(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final outline = Path()
      ..addRRect(RRect.fromRectAndRadius(
        const Offset(0.5, 0.5) & Size(size.width - 1, size.height - 1),
        const Radius.circular(12),
      ));
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final metric in outline.computeMetrics()) {
      for (double start = 0; start < metric.length; start += 8) {
        final end = start + 4;
        canvas.drawPath(metric.extractPath(start, end > metric.length ? metric.length : end), paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedOutline oldDelegate) => oldDelegate.color != color;
}

const _onlineGreen = Color(0xFF28C840);

bool _isDark(BuildContext context) => Theme.of(context).brightness == Brightness.dark;

Color _surface(BuildContext context) =>
    _isDark(context) ? MyTheme.macDarkSurface : Colors.white;

Color _hairline(BuildContext context) =>
    _isDark(context) ? const Color(0x24FFFFFF) : const Color(0x21000000);

Color _muted(BuildContext context) =>
    _isDark(context) ? const Color(0xFFAEAEB2) : const Color(0xFF6E6E73);

Widget _dot(Color color) => Container(
      width: 6,
      height: 6,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );

Widget _badge(Widget child, {bool filled = false}) => Container(
      width: 21,
      height: 21,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: filled ? MyTheme.accent : MyTheme.accent.withOpacity(0.14),
        borderRadius: BorderRadius.circular(6),
      ),
      child: child,
    );

Widget _navBadge(IconData icon) =>
    _badge(Icon(icon, size: 13, color: MyTheme.accent));

Widget _platformImage(Peer peer, double size) => peer.platform.isEmpty
    ? Icon(Icons.desktop_windows, size: size, color: MyTheme.accent)
    : getPlatformImage(peer.platform, size: size);

Widget _peerBadge(Peer peer) => _badge(_platformImage(peer, 14));

Widget _card(BuildContext context, Widget child) => Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _surface(context),
        border: Border.all(color: _hairline(context), width: 0.5),
        borderRadius: BorderRadius.circular(16),
      ),
      child: child,
    );
