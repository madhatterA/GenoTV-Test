import 'dart:async';

import 'package:intl/intl.dart';

import '../l10n/app_text.dart';
import '../l10n_gen/app_strings.dart';
import '../platform/adaptive_behavior.dart';
import '../components/app_row.dart';
import '../components/app_text_field.dart';
import '../platform/form_factor.dart';
import '../navigation/page_top_inset.dart';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../components/ambient_background.dart';
import '../navigation/app_page_route.dart';
import '../navigation/page_back_button.dart';
import '../navigation/page_entry_focus.dart';
import '../navigation/sidebar.dart';
import '../theme/rivulet_tokens.dart';
import 'diagnostics_screen.dart';
import '../components/app_version_mark.dart';
import 'settings_catalog.dart';
import 'settings_controls.dart';
import 'subtitle_style_preview.dart';
import '../update/update_dialogs.dart';

import 'package:phosphor_flutter/phosphor_flutter.dart';

const List<int> _skipForwardSeconds = <int>[10, 30, 60];

/// The Settings screen, built from [settingDefs]: ten sections, Basic /
/// Advanced / Expert visibility, every value persisted through [settings].
///
/// [available] holds the capabilities this platform has; a setting that
/// requires one that is absent is never shown.
/// Bytes on disk for the pictures, saved answers and stream lists.
typedef SavedDataSizes = ({int pictures, int answers, int streamLists});

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    required this.settings,
    required this.capabilities,
    required this.available,
    this.playbackDiagnostics = const <String, String>{},
    this.liveDiagnostics,
    this.audioDevices = const <AudioDevice>[],
    this.displayChoices = const <String, String>{},
    this.displayChoicesListenable,
    this.settingNotes = const <String, String>{},
    this.onClearCache,
    this.onCacheUsed,
    this.onSavedSizes,
    this.onClearSaved,
    this.providersPage,
    this.titleApiPage,
    this.networkRoutesPage,
    this.parentalControlsPage,
    this.readLogTail,
    this.onExportLogs,
    this.appVersion,
    this.onClearLogs,
    this.logSizeBytes,
    this.section,
    this.logDirectory,
    this.previousCrash = false,
    this.crashLogText,
    this.updateController,
    super.key,
  });

  final SettingSection? section;

  /// Shown on the diagnostics page so the log files can be found.
  final String? logDirectory;
  final bool previousCrash;
  final String Function()? crashLogText;
  final AppSettings settings;
  final CapabilityReport capabilities;
  final Set<SettingCapability> available;
  final Map<String, String> playbackDiagnostics;

  /// Live playback rows; when set, the diagnostics page follows them.
  final ValueListenable<Map<String, String>>? liveDiagnostics;
  final List<AudioDevice> audioDevices;
  final Map<String, String> displayChoices;
  final ValueListenable<Map<String, String>>? displayChoicesListenable;
  final Map<String, String> settingNotes;

  /// Deletes the cached data of streams that are not open and returns the
  /// bytes freed. Without it the Clear cache row is not shown.
  final Future<int> Function()? onClearCache;

  /// Bytes the stream cache holds now; shown next to the cache size limit.
  final Future<int> Function()? onCacheUsed;

  /// Bytes the app keeps on disk for pictures, saved answers and stream lists.
  final Future<SavedDataSizes> Function()? onSavedSizes;

  /// Deletes those three stores and returns the bytes freed.
  final Future<int> Function()? onClearSaved;

  /// Settings → Providers (accounts, sign-in, Buy); listed first when set.
  final WidgetBuilder? providersPage;
  final WidgetBuilder? titleApiPage;

  /// Settings → Advanced → Network routes; the row is not shown without it.
  final WidgetBuilder? networkRoutesPage;

  /// Settings → Parental controls; the row is not shown without it.
  final WidgetBuilder? parentalControlsPage;

  /// Log tools (Settings → Diagnostics). The tail loader, the export (saves the file and
  /// returns where it went) and the clear.
  final Future<List<String>> Function()? readLogTail;
  final Future<String> Function(String deviceInfo)? onExportLogs;

  /// App version and build, first line of the device info block in viewed and exported logs.
  final String? appVersion;
  final Future<void> Function()? onClearLogs;
  final int Function()? logSizeBytes;

  /// Optional auto-update controller; strictly hidden when `null` or unsupported.
  final AppUpdateController? updateController;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

/// The order of the root list (Sources sits between Display and Network).
const _sectionOrder = <SettingSection>[
  SettingSection.languages,
  SettingSection.playback,
  SettingSection.subtitles,
  SettingSection.audio,
  SettingSection.video,
  SettingSection.display,
  SettingSection.streaming,
  SettingSection.downloads,
  SettingSection.performance,
  SettingSection.advanced,
];

class _SettingsScreenState extends State<SettingsScreen> {
  final TextEditingController _find = TextEditingController();
  String _findText = '';

  AppSettings get _settings => widget.settings;

  Map<String, String> get _displayChoices =>
      widget.displayChoicesListenable?.value ?? widget.displayChoices;

  final FocusNode _firstSection = FocusNode(debugLabel: 'first-section');
  final FocusNode _firstSetting = FocusNode(debugLabel: 'first-setting');
  final FocusNode _searchNode = FocusNode(debugLabel: 'settings-search');
  final FocusNode _searchRowNode = FocusNode(debugLabel: 'settings-search-row');
  PageEntry? _entry;

  @override
  void initState() {
    super.initState();
    widget.displayChoicesListenable?.addListener(_refresh);
    _entry = PageEntryFocus.register(
      context,
      widget.section == null ? _firstSection : _firstSetting,
    );
  }

  @override
  void didUpdateWidget(covariant SettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.displayChoicesListenable != widget.displayChoicesListenable) {
      oldWidget.displayChoicesListenable?.removeListener(_refresh);
      widget.displayChoicesListenable?.addListener(_refresh);
    }
  }

  @override
  void dispose() {
    _entry?.release(_firstSection);
    _entry?.release(_firstSetting);
    _firstSection.dispose();
    _firstSetting.dispose();
    _searchNode.dispose();
    _searchRowNode.dispose();
    _find.dispose();
    widget.displayChoicesListenable?.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _setAdvanced(bool value) async {
    await _settings.setShowAdvanced(value);
    _refresh();
  }

  /// What Diagnostics shows, as text: always current, appended to every viewed or exported log.
  String _deviceInfo() {
    final playback = widget.liveDiagnostics?.value ?? widget.playbackDiagnostics;
    final text = diagnosticsText(
      widget.capabilities,
      playback,
      logDirectory: widget.logDirectory,
    );
    return [if (widget.appVersion != null) 'appVersion: ${widget.appVersion}', text].join('\n');
  }

  void _openDiagnostics() => pushAndRestoreFocus<void>(
    Navigator.of(context),
    AppPageRoute<void>(
      builder: (_) => DiagnosticsScreen(
        report: widget.capabilities,
        playbackDiagnostics: widget.playbackDiagnostics,
        live: widget.liveDiagnostics,
        logDirectory: widget.logDirectory,
        previousCrash: widget.previousCrash,
        crashLogText: widget.crashLogText,
        settings: _settings,
        readLogTail: widget.readLogTail,
        onExportLogs: widget.onExportLogs,
        onClearLogs: widget.onClearLogs,
        logSizeBytes: widget.logSizeBytes,
        deviceInfo: _deviceInfo,
      ),
    ),
  );

  /// Settings that predate the schema and keep their storage keys.
  List<Widget> _legacyRows(
    SettingSection section, {
    FocusNode? firstFocusNode,
  }) {
    switch (section) {
      case SettingSection.playback:
        return <Widget>[
          SettingChoiceRow(
            key: const ValueKey<String>('skip-forward-setting'),
            focusNode: firstFocusNode,
            title: AppStrings.of(context).settings_skipForward,
            value: _settings.skipForward.inSeconds.toString(),
            options: <String>[for (final s in _skipForwardSeconds) '$s'],
            labelOf: (v) => AppStrings.of(context).settings_seconds(
              NumberFormat(
                '0',
                AppStrings.of(context).localeName,
              ).format(int.parse(v)),
            ),
            onChanged: (v) async {
              await _settings.setSkipForward(Duration(seconds: int.parse(v)));
              _refresh();
            },
          ),
        ];
      default:
        return const <Widget>[];
    }
  }

  String? _settingNote(SettingDef def) {
    if (widget.settingNotes.containsKey(def.id)) {
      return widget.settingNotes[def.id];
    }
    if (def.id == 'audio.outputDevice' || def.id == 'audio.passthroughDevice') {
      final saved = _settings.values.read<String>(def);
      if (saved.isNotEmpty &&
          saved != 'Auto' &&
          !widget.audioDevices.any((device) => device.id == saved)) {
        return AppStrings.of(context).settings_deviceUnavailable;
      }
    }
    if (def.id == 'audio.passthrough' &&
        _settings.values.read<String>(def) == 'Enabled' &&
        !<String>['dolbyDigital', 'ddPlus', 'dts', 'trueHd', 'dtsHd'].any(
          (id) =>
              _settings.values.read<String>(
                settingById('audio.receiver.$id'),
              ) ==
              'Enabled',
        )) {
      return AppStrings.of(context).settings_noReceiverFormats;
    }
    return null;
  }

  List<Widget> _rows(
    SettingSection section, {
    bool Function(SettingDef def)? where,
    Set<String>? seen,
    FocusNode? firstFocusNode,
  }) {
    var nextEntry = firstFocusNode;
    FocusNode? claimEntry() {
      final node = nextEntry;
      nextEntry = null;
      return node;
    }

    final strings = AppStrings.of(context);
    final profile = AdaptiveBehavior.of(context);
    final windows = widget.capabilities.diagnostics['os'] == 'windows';
    final fixed =
        _settings.values.read<String>(settingById('audio.outputMode')) ==
        'Fixed';
    final stereo =
        _settings.values.read<String>(settingById('audio.speakerLayout')) ==
        'Stereo';
    final iec = widget.capabilities.diagnostics['audioPcmIsIec958'] == 'true';
    final passthrough = widget.capabilities.audioPassthrough && !fixed;
    final selected = _settings.values.read<String>(
      settingById('audio.outputDevice'),
    );
    final selectedExists = widget.audioDevices.any((d) => d.id == selected);
    final passthroughIds =
        widget.capabilities.diagnostics['audioPassthroughDevices']
            ?.split('\n')
            .toSet() ??
        <String>{};
    final legacy = where == null
        ? _legacyRows(section, firstFocusNode: nextEntry)
        : const <Widget>[];
    if (legacy.isNotEmpty) nextEntry = null;
    return <Widget>[
      ...legacy,
      for (final def in visibleSettings(
        section,
        os: widget.capabilities.diagnostics['os'],
        showAdvanced: _settings.showAdvanced,
        available: windows && fixed
            ? widget.available.difference({SettingCapability.audioPassthrough})
            : widget.available,
        passthroughFormats: switch (widget.capabilities.diagnostics['os']) {
          'android' || 'windows' => widget.capabilities.passthroughFormats,
          // Kodi macOS 1.5.2: the E-AC3 tick box is hidden (darwin.xml).
          'macos' =>
            widget.capabilities.passthroughFormats
                .where((format) => format != 'eac3')
                .toList(),
          _ => null,
        },
      ))
        if ((where == null || where(def)) &&
            (seen == null || seen.add(def.id)) &&
            (def.id != 'display.fullscreenMode' ||
                profile.formFactor == FormFactor.desktop) &&
            (!windows ||
            (def.id != 'audio.passthroughDevice' || passthrough) &&
                (def.id != 'audio.stereoUpmix' ||
                    widget.capabilities.audioPassthrough ||
                    !stereo) &&
                (def.id != 'audio.speakerLayout' || !iec) &&
                (def.id != 'audio.sampleRate' || fixed || iec) &&
                (def.id != 'audio.ac3Transcode' ||
                    (stereo || iec) &&
                        _settings.values.read<String>(
                              settingById('audio.receiver.dolbyDigital'),
                            ) !=
                            'Disabled')))
          SettingRow(
            key: ValueKey<String>('setting-${def.id}'),
            def: def,
            values: _settings.values,
            focusNode: claimEntry(),
            onChanged: _refresh,
            onOpenPage: _openDiagnostics,
            choices:
                def.id == 'display.refreshRate' &&
                    widget.capabilities.diagnostics['os'] == 'android'
                ? <String, String>{
                    'auto': AppStrings.of(context).common_auto,
                    for (final rate
                        in (widget
                                    .capabilities
                                    .diagnostics['display.refreshRates'] ??
                                '')
                            .split(','))
                      if (double.tryParse(rate) case final value?
                          when value.isFinite && value > 0)
                        rate: choiceLabel(def, rate, strings),
                  }
                : def.id == 'display.monitor' && _displayChoices.isNotEmpty
                ? _displayChoices
                : def.id == 'audio.outputDevice' ||
                      def.id == 'audio.passthroughDevice'
                ? <String, String>{
                    'Auto': AppStrings.of(context).common_auto,
                    for (final device in widget.audioDevices)
                      if (!windows ||
                          def.id != 'audio.passthroughDevice' ||
                          passthroughIds.contains(device.id))
                        device.id: device.name,
                  }
                : def.id == 'audio.sampleRate' &&
                      const {
                        'android',
                        'ios',
                        'windows',
                      }.contains(widget.capabilities.diagnostics['os'])
                ? <String, String>{
                    'Auto': AppStrings.of(context).common_auto,
                    for (final device in widget.audioDevices)
                      if (device.id == selected ||
                          (!selectedExists && device.isCurrent))
                        for (final rate in device.supportedSampleRates)
                          '$rate': choiceLabel(def, '$rate', strings),
                  }
                : null,
            note: _settingNote(def),
          ),
      if (where == null &&
          section == SettingSection.streaming &&
          widget.onCacheUsed != null)
        SettingValueRow(
          key: const ValueKey<String>('cache-used'),
          title: strings.settings_cacheUsed,
          load: () async => strings.settings_cacheUsedValue(
            _size(await widget.onCacheUsed!(), strings),
            choiceLabel(
              settingById('streaming.cacheSizeLimit'),
              _settings.values.read<String>(
                settingById('streaming.cacheSizeLimit'),
              ),
              strings,
            ),
          ),
        ),
      if (where == null &&
          section == SettingSection.streaming &&
          widget.onClearCache != null)
        SettingActionRow(
          key: const ValueKey<String>('clear-cache'),
          focusNode: claimEntry(),
          title: AppStrings.of(context).settings_clearCache,
          run: () async => _freed(await widget.onClearCache!(), strings),
        ),
      if (where == null &&
          section == SettingSection.streaming &&
          widget.onSavedSizes != null &&
          widget.onClearSaved != null) ...[
        for (final (key, title, pick) in <(String, String, int Function(SavedDataSizes))>[
          ('saved-pictures', strings.settings_savedPictures, (s) => s.pictures),
          ('saved-answers', strings.settings_savedAnswers, (s) => s.answers),
          ('saved-lists', strings.settings_savedStreamLists, (s) => s.streamLists),
        ])
          SettingValueRow(
            key: ValueKey<String>(key),
            title: title,
            load: () async => _savedSize(pick(await widget.onSavedSizes!()), strings),
          ),
        SettingActionRow(
          key: const ValueKey<String>('clear-saved'),
          title: strings.settings_clearSaved,
          confirm: strings.settings_clearSavedConfirm,
          run: () async => _freed(await widget.onClearSaved!(), strings),
          onDone: () => setState(() {}),
        ),
      ],
    ];
  }

  static String _size(int bytes, AppStrings strings) {
    const mib = 1024 * 1024;
    if (bytes < 1024 * mib) {
      return '${NumberFormat('0', strings.localeName).format((bytes / mib).round())} MB';
    }
    return '${NumberFormat('0.0', strings.localeName).format(bytes / (1024 * mib))} GB';
  }

  static String _savedSize(int bytes, AppStrings strings) => bytes < 1024 * 1024
      ? '${NumberFormat('0', strings.localeName).format((bytes / 1024).round())} KB'
      : _size(bytes, strings);

  static String _freed(int bytes, AppStrings strings) {
    const mib = 1024 * 1024;
    if (bytes < mib) return strings.settings_nothingToClear;
    if (bytes < 1024 * mib) {
      return strings.settings_freedMb(
        NumberFormat('0', strings.localeName).format((bytes / mib).round()),
      );
    }
    return strings.settings_freedGb(
      NumberFormat('0.0', strings.localeName).format(bytes / (1024 * mib)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sections = [
      for (final section in _sectionOrder)
        if (section != SettingSection.advanced || _settings.showAdvanced)
          section,
    ];
    final profile = AdaptiveBehavior.of(context);
    final sizes = AdaptiveBehavior.sizesOf(context);
    final gutter = RivuletSpacing.gutterOf(context);
    final gap = RivuletSpacing.rowGap(profile.formFactor);
    return AmbientBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            FocusTraversalGroup(
              policy: ReadingOrderTraversalPolicy(),
              child: SingleChildScrollView(
                key: widget.section == null
                    ? const ValueKey<String>('settings-root-scroll')
                    : ValueKey<String>('detail-${widget.section!.name}'),
                padding: EdgeInsets.fromLTRB(
                  gutter,
                  pageTopInsetOf(context),
                  gutter,
                  gutter + MediaQuery.paddingOf(context).bottom,
                ),
                child: Align(
                  alignment: Alignment.topLeft,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: sizes.settingsContentMaxWidth,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        AppText(
                          widget.section == null
                              ? AppStrings.of(context).common_settings
                              : sectionInfo(
                                  AppStrings.of(context),
                                )[widget.section]!.$1,
                          style: RivuletTokens.of(context).typeStyles.title,
                        ),
                        SizedBox(height: gap),
                        widget.section == null
                            ? _sectionList(sections)
                            : _detail(widget.section!),
                        const SizedBox(height: RivuletSpacing.s24),
                        const AppVersionMark(),
                        if (widget.section == null) ...[
                          const SizedBox(height: RivuletSpacing.s24),
                          AppText(
                            AppStrings.of(context).settings_credits,
                            textAlign: TextAlign.center,
                            style: RivuletTokens.of(context).typeStyles.body,
                          ),
                          const SizedBox(height: RivuletSpacing.s8),
                          Center(
                            child: Image.asset(
                              'assets/attribution/tmdb.png',
                              key: const ValueKey<String>('tmdb-credit-logo'),
                              package: 'ui',
                              width: 52,
                              semanticLabel: 'TMDB',
                            ),
                          ),
                          const SizedBox(height: RivuletSpacing.s8),
                          AppText(
                            AppStrings.of(context).settings_tmdbCredit,
                            key: const ValueKey<String>('tmdb-credit'),
                            textAlign: TextAlign.center,
                            style: RivuletTokens.of(context).typeStyles.caption,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (widget.section != null) const PageBackButton(),
          ],
        ),
      ),
    );
  }

  /// One row of the top-level list (same look as the section rows below).
  Widget _sectionRow({
    required Key key,
    required String label,
    required IconData icon,
    required VoidCallback onActivate,
    FocusNode? focusNode,
  }) => AppRow(
    key: key,
    focusNode: focusNode,
    label: label,
    icon: icon,
    caret: true,
    onActivate: onActivate,
  );

  Widget _pageRow(
    String key,
    String label,
    IconData icon,
    WidgetBuilder page, {
    FocusNode? focusNode,
  }) => _sectionRow(
    key: ValueKey<String>(key),
    focusNode: focusNode,
    label: label,
    icon: icon,
    onActivate: () => pushAndRestoreFocus<void>(
      Navigator.of(context),
      AppPageRoute<void>(builder: page),
    ),
  );

  bool _focusDesktopSidebar(FocusNode from) {
    FocusNode? scope = from.enclosingScope;
    while (scope != null) {
      for (final descendant in scope.descendants) {
        final sidebar = descendant.context
            ?.findAncestorStateOfType<DesktopSidebarState>();
        if (sidebar != null) {
          sidebar.focusActive();
          return true;
        }
      }
      scope = scope.parent;
    }
    return false;
  }

  bool _focusClearButton() {
    final clear = _searchRowNode.traversalDescendants
        .where(
          (n) =>
              n != _searchNode &&
              n is! FocusScopeNode &&
              n.canRequestFocus &&
              !n.skipTraversal,
        )
        .firstOrNull;
    if (clear == null) return false;
    clear.requestFocus();
    return true;
  }

  KeyEventResult _onSearchFieldKey(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.arrowDown && _searchRowNode.hasFocus) {
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null &&
          primary.focusInDirection(TraversalDirection.down)) {
        return KeyEventResult.handled;
      }
      if (_findText.isEmpty &&
          _firstSection.context != null &&
          _firstSection.canRequestFocus) {
        _firstSection.requestFocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (AdaptiveBehavior.formFactorOf(context) == FormFactor.tv ||
        event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.escape && _searchRowNode.hasFocus) {
      if (_findText.isNotEmpty || _find.text.isNotEmpty) {
        _find.clear();
        setState(() => _findText = '');
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          if (_firstSection.context != null && _firstSection.canRequestFocus) {
            _firstSection.requestFocus();
          } else if (!_focusDesktopSidebar(_searchNode)) {
            _searchNode.unfocus();
          }
        });
        return KeyEventResult.handled;
      }
      if (_focusDesktopSidebar(_searchNode)) {
        return KeyEventResult.handled;
      }
      if (_firstSection.context != null && _firstSection.canRequestFocus) {
        _firstSection.requestFocus();
      } else {
        _searchNode.unfocus();
      }
      return KeyEventResult.handled;
    }
    if (_searchNode.hasPrimaryFocus && key == LogicalKeyboardKey.arrowLeft) {
      final selection = _find.selection;
      final atStart =
          _find.text.isEmpty ||
          (selection.isCollapsed && selection.baseOffset <= 0);
      if (atStart && _focusDesktopSidebar(_searchNode)) {
        return KeyEventResult.handled;
      }
    }
    if (_searchNode.hasPrimaryFocus && key == LogicalKeyboardKey.arrowRight) {
      final selection = _find.selection;
      final atEnd =
          _find.text.isNotEmpty &&
          selection.isCollapsed &&
          selection.baseOffset >= _find.text.length;
      if (atEnd && _focusClearButton()) {
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  Widget _searchField() => Padding(
    padding: const EdgeInsets.only(bottom: RivuletSpacing.s16),
    child: Focus(
      focusNode: _searchRowNode,
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _onSearchFieldKey,
      child: AppTextField(
        fieldKey: const ValueKey<String>('settings-search'),
        focusNode: _searchNode,
        controller: _find,
        icon: PhosphorIconsRegular.magnifyingGlass,
        hint: AppStrings.of(context).settings_searchHint,
        onChanged: (value) => setState(() => _findText = value.trim()),
      ),
    ),
  );

  /// Settings whose title or description contains the typed text.
  Widget _searchResults(List<SettingSection> sections) {
    final strings = AppStrings.of(context);
    final needle = _findText.toLowerCase();
    final seen = <String>{};
    final rows = <Widget>[
      for (final section in sections)
        ..._rows(
          section,
          seen: seen,
          where: (def) =>
              settingLabel(def, strings).toLowerCase().contains(needle) ||
              settingDescription(def, strings).toLowerCase().contains(needle),
        ),
    ];
    if (rows.isEmpty) {
      return Padding(
        key: const ValueKey<String>('settings-search-none'),
        padding: const EdgeInsets.all(RivuletSpacing.s16),
        child: AppText(strings.settings_searchNone),
      );
    }
    return AppRowGroup(children: rows);
  }

  Widget _sectionList(List<SettingSection> sections) {
    if (_findText.isNotEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [_searchField(), _searchResults(sections)],
      );
    }
    return _rootList(sections);
  }

  Widget _rootList(List<SettingSection> sections) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (AdaptiveBehavior.of(context).formFactor != FormFactor.tv)
        _searchField(),
      AppRowGroup(
        children: [
          for (final section in sections) ...[
            _sectionRow(
              key: ValueKey<String>('section-${section.name}'),
              focusNode: section == sections.first ? _firstSection : null,
              label: sectionInfo(AppStrings.of(context))[section]!.$1,
              icon: sectionInfo(AppStrings.of(context))[section]!.$2,
              onActivate: () => pushAndRestoreFocus<void>(
                Navigator.of(context),
                AppPageRoute<void>(
                  builder: (_) => SettingsScreen(
                    settings: widget.settings,
                    capabilities: widget.capabilities,
                    available: widget.available,
                    playbackDiagnostics: widget.playbackDiagnostics,
                    liveDiagnostics: widget.liveDiagnostics,
                    logDirectory: widget.logDirectory,
                    previousCrash: widget.previousCrash,
                    crashLogText: widget.crashLogText,
                    audioDevices: widget.audioDevices,
                    displayChoices: widget.displayChoices,
                    displayChoicesListenable: widget.displayChoicesListenable,
                    settingNotes: widget.settingNotes,
                    onClearCache: widget.onClearCache,
                    onCacheUsed: widget.onCacheUsed,
                    onSavedSizes: widget.onSavedSizes,
                    onClearSaved: widget.onClearSaved,
                    networkRoutesPage: widget.networkRoutesPage,
                    section: section,
                  ),
                ),
              ),
            ),
            if (section == SettingSection.display) ...[
              if (widget.providersPage case final page?)
                _pageRow(
                  'section-providers',
                  AppStrings.of(context).settings_providers,
                  PhosphorIconsRegular.plugs,
                  page,
                ),
              if (widget.titleApiPage case final page?)
                _pageRow(
                  'section-titleapi',
                  AppStrings.of(context).settings_titleApi,
                  PhosphorIconsRegular.globe,
                  page,
                ),
            ],
          ],
        ],
      ),
      const SizedBox(height: RivuletSpacing.s24),
      AppRowGroup(
        children: [
          _languageRow(),
          if (widget.parentalControlsPage case final page?)
            _pageRow(
              'section-parental-controls',
              AppStrings.of(context).settings_parental_title,
              PhosphorIconsRegular.shieldCheck,
              page,
            ),
          SettingToggleRow(
            key: const ValueKey<String>('advanced-toggle'),
            title: AppStrings.of(context).settings_advancedMode,
            description: AppStrings.of(context).settings_desc_advancedMode,
            value: _settings.showAdvanced,
            onChanged: _setAdvanced,
          ),
          _sectionRow(
            key: const ValueKey<String>('diagnostics-row'),
            label: AppStrings.of(context).settings_diagnostics,
            icon: PhosphorIconsRegular.info,
            onActivate: _openDiagnostics,
          ),
        ],
      ),
      if (widget.updateController case final controller?)
        _UpdateSettingsGroup(
          key: ObjectKey(controller),
          controller: controller,
        ),
    ],
  );

  Widget _languageRow() {
    final strings = AppStrings.of(context);
    return SettingChoiceRow(
      key: const ValueKey<String>('setting-app.language'),
      title: strings.settings_language_title,
      value: _settings.language,
      options: appLanguageSetting.choices,
      labelOf: (code) => switch (code) {
        'en' => strings.settings_language_en,
        'fa' => strings.settings_language_fa,
        _ => strings.settings_language_system,
      },
      onChanged: (code) async {
        await _settings.setLanguage(code);
        _refresh();
      },
    );
  }

  Widget _detail(SettingSection section) {
    final hasNetworkRoutes =
        section == SettingSection.advanced && widget.networkRoutesPage != null;
    final group = AppRowGroup(
      children: [
        if (hasNetworkRoutes)
          _pageRow(
            'section-network-routes',
            AppStrings.of(context).settings_networkRoutes,
            PhosphorIconsRegular.graph,
            widget.networkRoutesPage!,
            focusNode: _firstSetting,
          ),
        ..._rows(
          section,
          firstFocusNode: hasNetworkRoutes ? null : _firstSetting,
        ),
      ],
    );
    if (section != SettingSection.subtitles) return group;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        SubtitleStylePreview(values: _settings.values),
        group,
      ],
    );
  }
}

/// Standalone Settings subpage hosting [ParentalControlsSection] with matching
/// chrome, back navigation, and reading-order TV/desktop focus traversal.
class ParentalControlsPage extends StatelessWidget {
  const ParentalControlsPage({
    required this.values,
    this.onChanged,
    super.key,
  });

  final SettingsValues values;
  final VoidCallback? onChanged;

  @override
  Widget build(BuildContext context) {
    final sizes = AdaptiveBehavior.sizesOf(context);
    final gutter = RivuletSpacing.gutterOf(context);
    return AmbientBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            FocusTraversalGroup(
              policy: ReadingOrderTraversalPolicy(),
              child: SingleChildScrollView(
                key: const ValueKey<String>('detail-parental-controls'),
                padding: EdgeInsets.fromLTRB(
                  gutter,
                  pageTopInsetOf(context),
                  gutter,
                  gutter + MediaQuery.paddingOf(context).bottom,
                ),
                child: Align(
                  alignment: Alignment.topLeft,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: sizes.settingsContentMaxWidth,
                    ),
                    child: ParentalControlsSection(
                      values: values,
                      onChanged: onChanged,
                    ),
                  ),
                ),
              ),
            ),
            const PageBackButton(),
          ],
        ),
      ),
    );
  }
}

/// Settings rows for the in-app auto-updater. Strictly hidden when
/// [UpdateState.isSupported] is `false` (iOS, tvOS, unsupported OS).
class _UpdateSettingsGroup extends StatelessWidget {
  const _UpdateSettingsGroup({required this.controller, super.key});

  final AppUpdateController controller;

  String _statusDescription(UpdateState state) {
    final current = formatUpdateVersionLabel(state.currentVersion);
    return switch (state.status) {
      UpdateStatus.checking => 'Checking for updates… ($current)',
      UpdateStatus.upToDate => 'You are up to date ($current)',
      UpdateStatus.available =>
        'Update available: ${formatUpdateVersionLabel(state.availableRelease?.tagName ?? '')} (current $current)',
      UpdateStatus.downloading => () {
        final pct = state.progress != null
            ? ' ${(state.progress!.clamp(0.0, 1.0) * 100).round()}%'
            : '';
        return 'Downloading update…$pct';
      }(),
      UpdateStatus.verifying => 'Verifying update integrity…',
      UpdateStatus.readyToInstall => 'Update ready to install',
      UpdateStatus.installing => 'Launching installer…',
      UpdateStatus.failed => state.errorMessage ?? 'Update check failed.',
      UpdateStatus.idle => 'Current version: $current',
    };
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<UpdateState>(
      initialData: controller.state,
      stream: controller.stateStream,
      builder: (context, snapshot) {
        final state = snapshot.data ?? controller.state;
        if (!state.isSupported) return const SizedBox.shrink();
        return Padding(
          key: const ValueKey<String>('update-settings-group'),
          padding: const EdgeInsets.only(top: RivuletSpacing.s24),
          child: AppRowGroup(
            children: [
              SettingToggleRow(
                key: const ValueKey<String>('update-auto-check'),
                title: 'Auto-check for updates',
                description: 'Check GitHub Releases automatically on startup',
                value: state.autoCheckEnabled,
                onChanged: (value) => controller.setAutoCheckEnabled(value),
              ),
              AppRow(
                key: const ValueKey<String>('update-check-now'),
                label: 'Check for Updates',
                icon: PhosphorIconsRegular.arrowClockwise,
                description: _statusDescription(state),
                onActivate: state.status == UpdateStatus.checking
                    ? null
                    : () {
                        if (state.status == UpdateStatus.readyToInstall) {
                          unawaited(
                            showUpdateReadyToInstallDialog(
                              context,
                              state: state,
                              onInstall: () =>
                                  unawaited(controller.installAndReopen()),
                              onLater: controller.dismissForSession,
                              onOpenPermissionSettings: () => unawaited(
                                controller.openInstallPermissionSettings(),
                              ),
                            ),
                          );
                        } else if (state.status == UpdateStatus.available &&
                            state.availableRelease != null) {
                          unawaited(
                            showUpdateAvailableDialog(
                              context,
                              state: state,
                              onUpdate: () =>
                                  unawaited(controller.startDownload()),
                              onLater: controller.dismissForSession,
                              onSkip: () =>
                                  unawaited(controller.skipCurrentVersion()),
                            ),
                          );
                        } else {
                          unawaited(controller.checkForUpdates(manual: true));
                        }
                      },
              ),
            ],
          ),
        );
      },
    );
  }
}
