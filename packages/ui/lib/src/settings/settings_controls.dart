import '../components/app_button.dart';
import 'package:intl/intl.dart';

import '../components/directional_icon.dart';
import '../l10n_gen/app_strings.dart';
import '../l10n/app_text.dart';
import '../components/app_dialog.dart';
import '../components/app_row.dart';
import '../components/app_switch.dart';
import '../components/orb_loader.dart';
import '../platform/adaptive_behavior.dart';

import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../components/app_text_field.dart';
import '../components/tinted_surface.dart';
import '../focus/focusable_action.dart';
import '../theme/rivulet_tokens.dart';
import 'settings_catalog.dart';

import 'package:phosphor_flutter/phosphor_flutter.dart';

/// Title, optional tag and a trailing control: the chrome every row shares.
class _RowShell extends StatelessWidget {
  const _RowShell({
    required this.title,
    this.description,
    this.tag,
    this.trailing,
    this.onActivate,
    this.focusNode,
  });

  final String title;
  final String? description;
  final String? tag;
  final Widget? trailing;
  final VoidCallback? onActivate;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final summary = _Summary.of(context);
    final tokens = RivuletTokens.of(context);
    final caption = tokens.typeStyles.caption.copyWith(
      color: tokens.colors.textSecondary,
    );
    return _shell(
      context,
      summary == null
          ? null
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                AppText(
                  summary,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: caption,
                ),
                if (description != null)
                  AppText(
                    description!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: caption,
                  ),
              ],
            ),
    );
  }

  Widget _shell(BuildContext context, Widget? both) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      AppRow(
        label: title,
        description: both == null ? description : null,
        descriptionWidget: both,
        trailing: trailing,
        onActivate: onActivate,
        focusNode: focusNode,
      ),
      if (tag != null)
        Padding(
          padding: const EdgeInsets.only(
            left: RivuletSpacing.s16,
            bottom: RivuletSpacing.s8,
          ),
          child: Align(alignment: Alignment.centerLeft, child: _Tag(tag!)),
        ),
    ],
  );
}

/// The plain sentence a [SettingRow] says about its setting, read by the
/// row's shell so the six row kinds need no extra parameter.
class _Summary extends InheritedWidget {
  const _Summary(this.text, {required super.child});

  final String text;

  static String? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_Summary>()?.text;

  @override
  bool updateShouldNotify(_Summary old) => text != old.text;
}

/// The small "Live" / "Restart" pill beside a row title.
class _Tag extends StatelessWidget {
  const _Tag(this.label);

  final String label;

  @override
  Widget build(BuildContext context) => TintedSurface(
    radius: RivuletRadius.xs,
    padding: const EdgeInsets.symmetric(
      horizontal: RivuletSpacing.s8,
      vertical: RivuletSpacing.s4,
    ),
    child: AppText(
      label,
      style: RivuletTokens.of(context).typeStyles.caption
          .copyWith(fontWeight: FontWeight.w600),
    ),
  );
}

class SettingToggleRow extends StatelessWidget {
  const SettingToggleRow({
    required this.title,
    required this.value,
    required this.onChanged,
    this.tag,
    this.description,
    this.focusNode,
    super.key,
  });

  final String title;
  final String? tag;
  final String? description;
  final bool value;
  final ValueChanged<bool> onChanged;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) => _RowShell(
    title: title,
    description: description,
    tag: tag,
    focusNode: focusNode,
    onActivate: () => onChanged(!value),
    trailing: AppSwitch(value: value),
  );
}

class SettingChoiceRow extends StatelessWidget {
  const SettingChoiceRow({
    required this.title,
    required this.value,
    required this.options,
    required this.labelOf,
    required this.onChanged,
    this.tag,
    this.description,
    this.focusNode,
    super.key,
  });

  final String title;
  final String? tag;
  final String? description;
  final String value;
  final List<String> options;
  final String Function(String) labelOf;
  final ValueChanged<String> onChanged;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) => _RowShell(
    title: title,
    description: description,
    tag: tag,
    focusNode: focusNode,
    onActivate: () async {
      final picked = await showAppChoiceDialog<String>(
        context: context,
        title: title,
        options: {for (final option in options) option: labelOf(option)},
        current: value,
      );
      if (picked != null && picked != value) onChanged(picked);
    },
    trailing: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 180),
          child: AppText(
            labelOf(value),
            overflow: TextOverflow.ellipsis,
            style: RivuletTokens.of(context).typeStyles.label.copyWith(
              color: RivuletTokens.of(context).colors.textSecondary,
            ),
          ),
        ),
        DirectionalIcon(
          PhosphorIconsRegular.caretRight,
          size: AdaptiveBehavior.sizesOf(context).iconGlyph,
          color: RivuletTokens.of(context).colors.textSecondary,
        ),
      ],
    ),
  );
}

/// A free-text field. Every edit is reported at once.
class SettingTextRow extends StatefulWidget {
  const SettingTextRow({
    required this.title,
    required this.initial,
    required this.onChanged,
    this.validate,
    this.tag,
    this.description,
    this.multiline = false,
    this.focusNode,
    super.key,
  });

  /// Several lines (a list of entries) instead of one.
  final bool multiline;
  final String title;
  final String? tag;
  final String? description;
  final String initial;
  final ValueChanged<String> onChanged;
  final String? Function(String)? validate;
  final FocusNode? focusNode;

  @override
  State<SettingTextRow> createState() => _SettingTextRowState();
}

class _SettingTextRowState extends State<SettingTextRow> {
  late String? _error = widget.validate?.call(widget.initial);
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _RowShell(
        title: widget.title,
        description: widget.description,
        tag: widget.tag,
      ),
      Padding(
        padding: const EdgeInsets.only(
          left: RivuletSpacing.s16,
          right: RivuletSpacing.s16,
          bottom: RivuletSpacing.s16,
        ),
        child: AppTextField(
          controller: _controller,
          focusNode: widget.focusNode,
          hint: AppStrings.of(context).common_default,
          minLines: widget.multiline ? 3 : 1,
          maxLines: widget.multiline ? 8 : 1,
          errorText: _error,
          onChanged: (value) {
            setState(() => _error = widget.validate?.call(value));
            if (_error == null) widget.onChanged(value);
          },
        ),
      ),
    ],
  );
}

/// A number with a range: minus / plus buttons around "value unit". Values
/// are clamped to [min]..[max] and move by [step].
class SettingStepperRow extends StatefulWidget {
  const SettingStepperRow({
    required this.title,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.unit,
    required this.onChanged,
    this.settingId,
    this.tag,
    this.description,
    this.zeroLabel,
    this.focusNode,
    super.key,
  });

  final String title;
  final String? settingId;
  final String? tag;
  final String? description;

  /// Shown instead of "0 unit" when 0 means unset ("Auto", "Unlimited").
  final String? zeroLabel;
  final double value;
  final double min;
  final double max;
  final double step;
  final String unit;
  final ValueChanged<double> onChanged;
  final FocusNode? focusNode;

  static String format(double v) => v == v.truncateToDouble()
      ? v.toInt().toString()
      : '${(v * 100).round() / 100}';

  @override
  State<SettingStepperRow> createState() => _SettingStepperRowState();
}

class _SettingStepperRowState extends State<SettingStepperRow> {
  // The remote reaches both buttons: Right on "-" moves to "+", Left on "+" back to "-".
  final _minus = FocusNode(debugLabel: 'stepper-minus');
  final _plus = FocusNode(debugLabel: 'stepper-plus');

  bool get _minusEnabled => widget.value > widget.min;
  bool get _plusEnabled => widget.value < widget.max;

  @override
  void dispose() {
    _minus.dispose();
    _plus.dispose();
    super.dispose();
  }

  void _move(double direction) {
    // Round away the binary noise of repeated 0.1 steps.
    final next = (widget.value + direction * widget.step).clamp(
      widget.min,
      widget.max,
    );
    final rounded = (next * 1000).round() / 1000;
    if (rounded <= widget.min &&
        _minus.hasPrimaryFocus &&
        _plus.canRequestFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _plus.canRequestFocus) _plus.requestFocus();
      });
    } else if (rounded >= widget.max &&
        _plus.hasPrimaryFocus &&
        _minus.canRequestFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _minus.canRequestFocus) _minus.requestFocus();
      });
    }
    widget.onChanged(rounded);
  }

  Widget _button(
    BuildContext context,
    IconData icon,
    String label,
    double direction,
    bool enabled,
    FocusNode node,
  ) {
    final action = MergeSemantics(
      child: FocusableAction(
        key: ValueKey<String>('${widget.title}-$label'),
        focusNode: node,
        enabled: enabled,
        onActivate: () => _move(direction),
        semanticLabel: AppStrings.of(context).settings_adjust(label, widget.title),
        focusRadius: BorderRadius.circular(RivuletRadius.full),
        child: TintedSurface(
          radius: RivuletRadius.full,
          child: SizedBox.square(
            dimension: AdaptiveBehavior.sizesOf(context).iconButton,
            child: Icon(icon, size: AdaptiveBehavior.sizesOf(context).iconGlyph),
          ),
        ),
      ),
    );
    final id = widget.settingId;
    if (id == null) return action;
    return KeyedSubtree(
      key: ValueKey<String>(
        'stepper-$id-${direction < 0 ? 'decrease' : 'increase'}',
      ),
      child: action,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = RivuletTokens.of(context).colors;
    final styles = RivuletTokens.of(context).typeStyles;
    final strings = AppStrings.of(context);
    final stepperCluster = FocusTraversalGroup(
      policy: OrderedTraversalPolicy(),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _button(
            context,
            PhosphorIconsRegular.minus,
            strings.settings_decrease,
            -1,
            _minusEnabled,
            _minus,
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 52, maxWidth: 84),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: RivuletSpacing.s8),
              child: Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: AppText(
                    widget.value == 0 && widget.zeroLabel != null
                        ? widget.zeroLabel!
                        : strings.settings_valueUnit(
                            strings.localeName == 'fa'
                                ? NumberFormat('0.##', 'fa').format(widget.value)
                                : SettingStepperRow.format(widget.value),
                            settingUnit(widget.unit, strings),
                          ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: styles.body.copyWith(color: colors.textPrimary),
                  ),
                ),
              ),
            ),
          ),
          _button(
            context,
            PhosphorIconsRegular.plus,
            strings.settings_increase,
            1,
            _plusEnabled,
            _plus,
          ),
        ],
      ),
    );
    Widget row = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      // DESIGN_SPEC §6.4 rule 6: Left/Right change the value.
      onKeyEvent: (_, event) {
        if (event is KeyUpEvent) return KeyEventResult.ignored;
        final direction = switch (event.logicalKey) {
          LogicalKeyboardKey.arrowLeft => -1.0,
          LogicalKeyboardKey.arrowRight => 1.0,
          _ => null,
        };
        if (direction == null) return KeyEventResult.ignored;
        // On a button the arrow moves between "-" and "+" first; at the end of the pair it changes the value.
        if (direction > 0 && _minus.hasPrimaryFocus && _plus.canRequestFocus) {
          _plus.requestFocus();
        } else if (direction < 0 &&
            _plus.hasPrimaryFocus &&
            _minus.canRequestFocus) {
          _minus.requestFocus();
        } else {
          _move(direction);
        }
        return KeyEventResult.handled;
      },
      child: _RowShell(
        title: widget.title,
        description: widget.description,
        tag: widget.tag,
        trailing: stepperCluster,
      ),
    );
    if (widget.focusNode != null) {
      row = Focus(
        focusNode: widget.focusNode,
        skipTraversal: true,
        onFocusChange: (focused) {
          if (!focused) return;
          final target = _minusEnabled ? _minus : _plus;
          if (target.canRequestFocus) target.requestFocus();
        },
        child: row,
      );
    }
    return row;
  }
}

/// A multi-select checklist of [options].
class SettingListRow extends StatelessWidget {
  const SettingListRow({
    required this.title,
    required this.options,
    required this.selected,
    required this.onChanged,
    required this.labelOf,
    this.tag,
    this.description,
    this.focusNode,
    super.key,
  });

  final String title;
  final String? tag;
  final String? description;
  final List<String> options;
  final List<String> selected;
  final String Function(String) labelOf;
  final ValueChanged<List<String>> onChanged;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _RowShell(title: title, description: description, tag: tag),
        for (var i = 0; i < options.length; i++)
          Semantics(
            checked: selected.contains(options[i]),
            child: AppRow(
              key: ValueKey<String>('list-option-${options[i]}'),
              focusNode: i == 0 ? focusNode : null,
              label: labelOf(options[i]),
              onActivate: () => onChanged(<String>[
                for (final o in options)
                  if (o == options[i]
                      ? !selected.contains(o)
                      : selected.contains(o))
                    o,
              ]),
              trailing: Icon(
                selected.contains(options[i])
                    ? PhosphorIconsFill.checkSquare
                    : PhosphorIconsRegular.square,
                size: AdaptiveBehavior.sizesOf(context).iconGlyph,
                color: selected.contains(options[i])
                    ? tokens.colors.accent
                    : tokens.colors.textSecondary,
              ),
            ),
          ),
      ],
    );
  }
}

/// A row that opens another page.
class SettingPageRow extends StatelessWidget {
  const SettingPageRow({
    required this.title,
    required this.onOpen,
    this.focusNode,
    super.key,
  });

  final String title;
  final VoidCallback onOpen;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) => AppRow(
    label: title,
    caret: true,
    focusNode: focusNode,
    onActivate: onOpen,
  );
}

/// A row that runs an action when activated and shows its outcome beside the
/// title (e.g. "Clear cache" -> "Freed 1.2 GB").
class SettingActionRow extends StatefulWidget {
  const SettingActionRow({
    required this.title,
    required this.run,
    this.icon = PhosphorIconsRegular.trash,
    this.confirm,
    this.onDone,
    this.focusNode,
    super.key,
  });

  final String title;
  final IconData icon;

  /// Called after the action finished (success or failure), e.g. to refresh a figure it changed.
  final VoidCallback? onDone;

  /// When set, a confirmation dialog with this text comes first; Cancel does nothing.
  final String? confirm;

  /// Runs the action and returns the outcome text.
  final Future<String> Function() run;
  final FocusNode? focusNode;

  @override
  State<SettingActionRow> createState() => _SettingActionRowState();
}

class _SettingActionRowState extends State<SettingActionRow> {
  String _outcome = '';
  bool _busy = false;

  Future<void> _go() async {
    if (_busy) return;
    final strings = AppStrings.of(context);
    if (widget.confirm case final text?) {
      final ok = await showAppDialog<bool>(
        context: context,
        builder: (context) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppText(widget.title, style: RivuletTokens.of(context).typeStyles.title),
            const SizedBox(height: RivuletSpacing.s16),
            AppText(text, style: RivuletTokens.of(context).typeStyles.body),
            const SizedBox(height: RivuletSpacing.s24),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: RivuletSpacing.s8,
              children: [
                AppButton.secondary(
                  key: const ValueKey<String>('confirm-cancel'),
                  label: strings.common_cancel,
                  onActivate: () => Navigator.pop(context, false),
                ),
                AppButton.primary(
                  key: const ValueKey<String>('confirm-ok'),
                  label: widget.title,
                  onActivate: () => Navigator.pop(context, true),
                ),
              ],
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    setState(() {
      _busy = true;
      _outcome = strings.settings_working;
    });
    String outcome;
    try {
      outcome = await widget.run();
    } catch (error, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'settings',
          context: ErrorDescription('while running ${widget.title}'),
        ),
      );
      outcome = strings.settings_failed;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _outcome = outcome;
    });
    widget.onDone?.call();
  }

  @override
  Widget build(BuildContext context) => _RowShell(
    title: widget.title,
    // The outcome sits under the title (two lines, ellipsis) so a long path never squeezes the title.
    description: _outcome.isEmpty ? null : _outcome,
    focusNode: widget.focusNode,
    onActivate: _go,
    trailing: _busy
        ? const OrbLoader.small()
        : Icon(
            widget.icon,
            color: RivuletTokens.of(context).colors.textSecondary,
          ),
  );
}

/// "Auto" / "Unlimited" for a number whose default 0 means unset; null where
/// 0 is a real value (borders, shadow, dialogue boost).
String? _zeroLabel(SettingDef def, AppStrings strings) {
  if (def.min != 0 || def.defaultValue != '0') return null;
  return switch (def.unit) {
    'px' || 'dB' => null,
    'KB/s' => strings.settings_unlimited,
    _ => strings.common_auto,
  };
}

/// The control for one schema [def], reading and writing [values].
/// [onChanged] runs after every successful write so the owner can rebuild.
class SettingRow extends StatelessWidget {
  const SettingRow({
    required this.def,
    required this.values,
    required this.onChanged,
    required this.onOpenPage,
    this.choices,
    this.note,
    this.focusNode,
    super.key,
  });

  final SettingDef def;
  final SettingsValues values;
  final VoidCallback onChanged;
  final VoidCallback onOpenPage;

  final Map<String, String>? choices;
  final String? note;
  final FocusNode? focusNode;

  Future<void> _write(Object value) async {
    await values.write(def, value);
    onChanged();
  }

  @override
  Widget build(BuildContext context) => _Summary(
    settingDescription(def, AppStrings.of(context)),
    child: Builder(builder: _control),
  );

  Widget _control(BuildContext context) {
    final strings = AppStrings.of(context);
    final title = settingLabel(def, strings);
    const String? tag = null;
    final notes = [
      applyNote(def, strings),
      note,
    ].whereType<String>().join('\n');
    final description = notes.isEmpty ? null : notes;
    final effectiveChoices =
        choices ??
        (def.id == 'subtitles.font'
            ? subtitleFontChoices(strings, current: values.read<String>(def))
            : null);
    if (effectiveChoices != null) {
      final saved = values.read<String>(def);
      final normalized =
          def.id == 'subtitles.font' && (saved.isEmpty || saved == 'Default')
          ? 'DejaVu Sans'
          : saved;
      return SettingChoiceRow(
        title: title,
        tag: tag,
        description: description,
        focusNode: focusNode,
        value: effectiveChoices.containsKey(normalized)
            ? normalized
            : effectiveChoices.keys.first,
        options: effectiveChoices.keys.toList(),
        labelOf: (value) => effectiveChoices[value] ?? value,
        onChanged: _write,
      );
    }
    switch (def.kind) {
      case SettingKind.toggle:
        return SettingToggleRow(
          title: title,
          description: description,
          tag: tag,
          focusNode: focusNode,
          value: values.read<bool>(def),
          onChanged: _write,
        );
      case SettingKind.choice:
        return SettingChoiceRow(
          title: title,
          description: description,
          tag: tag,
          focusNode: focusNode,
          value: values.read<String>(def),
          options: <String>[
            if (!def.choices.contains(def.defaultValue)) def.defaultValue,
            ...def.choices,
          ],
          labelOf: (v) => choiceLabel(def, v, strings),
          onChanged: _write,
        );
      case SettingKind.number:
        return SettingStepperRow(
          title: title,
          settingId: def.id,
          description: description,
          tag: tag,
          focusNode: focusNode,
          value: values.read<double>(def),
          min: def.min!,
          max: def.max!,
          step: def.step!,
          unit: def.unit!,
          zeroLabel: _zeroLabel(def, strings),
          onChanged: _write,
        );
      case SettingKind.text:
      case SettingKind.path:
        return SettingTextRow(
          title: title,
          description: description,
          tag: tag,
          focusNode: focusNode,
          initial: values.read<String>(def),
          multiline: def.id == 'advanced.customMpvOptions',
          validate: def.id == 'languages.trackPriority'
              ? (value) {
                  if (values.validatePriority(value) == null) return null;
                  final token = value
                      .split(',')
                      .map((part) => part.trim())
                      .firstWhere(
                        (part) =>
                            part.isEmpty ||
                            values.validatePriority(part) != null,
                      );
                  return strings.settings_invalidTrackRule(token);
                }
              : null,
          onChanged: _write,
        );
      case SettingKind.list:
        return SettingListRow(
          title: title,
          description: description,
          tag: tag,
          focusNode: focusNode,
          options: def.choices,
          selected: values.read<List<String>>(def),
          labelOf: (value) => choiceLabel(def, value, strings),
          onChanged: _write,
        );
      case SettingKind.page:
        return SettingPageRow(
          title: title,
          focusNode: focusNode,
          onOpen: onOpenPage,
        );
    }
  }
}

/// A read-only row whose value is loaded when the row appears.
class SettingValueRow extends StatelessWidget {
  const SettingValueRow({required this.title, required this.load, super.key});

  final String title;
  final Future<String> Function() load;

  @override
  Widget build(BuildContext context) => FutureBuilder<String>(
    future: load(),
    builder: (context, snapshot) => _RowShell(
      title: title,
      trailing: AppText(
        snapshot.data ?? '',
        style: RivuletTokens.of(context).typeStyles.caption,
      ),
    ),
  );
}
