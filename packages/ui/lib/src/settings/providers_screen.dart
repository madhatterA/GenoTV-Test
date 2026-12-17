import '../l10n_gen/app_strings.dart';
import '../l10n/app_text.dart';
import '../components/app_dialog.dart';
import '../components/app_button.dart';
import '../navigation/page_top_inset.dart';
import '../platform/adaptive_behavior.dart';

import 'dart:async';

import 'domain_editor.dart';

import 'package:contracts/contracts.dart' show ProviderFailure;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../components/ambient_background.dart';
import '../components/app_chip.dart';
import '../components/app_toast.dart';
import '../components/buy_button.dart';
import '../components/app_text_field.dart';
import '../components/orb_loader.dart';
import '../components/tinted_surface.dart';
import '../navigation/page_back_button.dart';
import '../theme/rivulet_tokens.dart';

/// How a provider signs in.
enum UiProviderLogin {
  /// Free: nothing to sign in to.
  none,

  /// Username and password.
  credentials,

  /// Username, password, and a user-entered CAPTCHA.
  captcha,

  /// A single personal API key.
  apiKey,

  /// Scan a code with a device already signed in.
  qr,

  /// The provider sells accounts but the app cannot sign in to it yet.
  unavailable,
}

class UiProviderAccount {
  const UiProviderAccount({
    required this.id,
    required this.name,
    this.login = UiProviderLogin.none,
    this.buyUrl,
    this.loggedIn = false,
    this.domain,
    this.domainCustom = false,
    this.signUp = false,
  });

  final String id;
  final String name;
  final UiProviderLogin login;

  /// The provider's own page for buying an account.
  final Uri? buyUrl;
  final bool loggedIn;

  /// The link is for signing up to a free account, not buying one.
  final bool signUp;

  /// The provider's main API domain in use (null: this provider has none).
  final String? domain;
  final bool domainCustom;

  bool get free => login == UiProviderLogin.none;
}

/// A QR sign-in in progress: [url] is what the QR encodes, [code] the same
/// code for typing in by hand.
class UiQrLogin {
  const UiQrLogin({
    required this.code,
    required this.url,
    this.expiresIn = const Duration(minutes: 5),
    this.pollEvery = const Duration(seconds: 3),
    this.onCancel,
  });

  final String code;
  final Uri url;

  /// How long the code is polled before it counts as expired (the viewer can ask for a new one).
  final Duration expiresIn;
  final Duration pollEvery;
  final VoidCallback? onCancel;
}

/// Settings → Providers: every provider, free ones first with a Free tag;
/// the others with sign-in and a Buy link (owner 2026-10-10).
class ProvidersScreen extends StatefulWidget {
  const ProvidersScreen({
    required this.load,
    required this.onCredentials,
    this.onStartCaptcha,
    this.onSubmitCaptcha,
    required this.onStartQr,
    required this.onPollQr,
    required this.onLogout,
    required this.onBuy,
    this.buyAsQr = false,
    this.copyLink,
    this.onDomain,
    super.key,
  });

  /// Saves a provider's domain (null/empty = built-in); returns an error
  /// message, or null when saved.
  final Future<String?> Function(String id, String? raw)? onDomain;

  final Future<List<UiProviderAccount>> Function() load;

  /// Returns an error message, or null when signed in.
  final Future<String?> Function(String id, String user, String password)
  onCredentials;
  final Future<Uint8List> Function(String id)? onStartCaptcha;
  final Future<String?> Function(
    String id,
    String user,
    String password,
    String captcha,
  )?
  onSubmitCaptcha;
  final Future<UiQrLogin> Function(String id) onStartQr;

  /// True once the code was approved and the session saved.
  final Future<bool> Function(String id, UiQrLogin login) onPollQr;
  final Future<void> Function(String id) onLogout;
  final Future<void> Function(Uri url) onBuy;

  /// No browser on this platform (tvOS): Buy shows the link as a QR code and short URL instead.
  final bool buyAsQr;

  /// Puts a link on the clipboard (the QR dialog's Copy link); defaults to the system clipboard.
  final Future<void> Function(String text)? copyLink;

  @override
  State<ProvidersScreen> createState() => _ProvidersScreenState();
}

class _ProvidersScreenState extends State<ProvidersScreen> {
  late Future<List<UiProviderAccount>> _accounts = widget.load();

  void _reload() => setState(() {
    _accounts = widget.load();
  });

  /// Effective login flow for an account; enforces QR-only sign-in for DigiMoviez.
  static UiProviderLogin _effectiveLogin(UiProviderAccount account) =>
      account.id == 'digimoviez' && account.login == UiProviderLogin.credentials
      ? UiProviderLogin.qr
      : account.login;

  Future<void> _login(UiProviderAccount account) async {
    final bool? done;
    final login = _effectiveLogin(account);
    if (login == UiProviderLogin.qr) {
      done = await showAppDialog<bool>(
        context: context,
        builder: (_) => _QrDialog(
          name: account.name,
          start: () => widget.onStartQr(account.id),
          poll: (qr) => widget.onPollQr(account.id, qr),
          onCopy:
              widget.copyLink ??
              (text) => Clipboard.setData(ClipboardData(text: text)),
          onOpen: widget.buyAsQr ? null : widget.onBuy,
        ),
      );
    } else if (login == UiProviderLogin.captcha) {
      final start = widget.onStartCaptcha;
      final submit = widget.onSubmitCaptcha;
      if (start == null || submit == null) return;
      done = await showAppDialog<bool>(
        context: context,
        builder: (_) => _Film2MediaLoginDialog(
          name: account.name,
          start: () => start(account.id),
          submit: (user, password, captcha) =>
              submit(account.id, user, password, captcha),
        ),
      );
    } else {
      done = await showAppDialog<bool>(
        context: context,
        builder: (_) => _CredentialsDialog(
          name: account.name,
          keyOnly: login == UiProviderLogin.apiKey,
          submit: (user, password) =>
              widget.onCredentials(account.id, user, password),
        ),
      );
    }
    if (done == true && mounted) _reload();
  }

  Future<void> _domain(UiProviderAccount account) async {
    final saved = await showDomainDialog(
      context,
      title: '${account.name} - ${AppStrings.of(context).domain_label}',
      current: account.domain ?? '',
      save: (raw) => widget.onDomain!(account.id, raw),
    );
    if (saved == true && mounted) _reload();
  }

  Future<void> _logout(UiProviderAccount account) async {
    await widget.onLogout(account.id);
    if (mounted) _reload();
  }

  @override
  Widget build(BuildContext context) {
    final sizes = AdaptiveBehavior.sizesOf(context);
    final gutter = RivuletSpacing.gutterOf(context);
    return AmbientBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            ListView(
              key: const ValueKey<String>('providers-list'),
              padding: EdgeInsets.fromLTRB(
                gutter,
                pageTopInsetOf(context),
                gutter,
                gutter + MediaQuery.paddingOf(context).bottom,
              ),
              children: [
                Align(
                  alignment: Alignment.topLeft,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: sizes.settingsContentMaxWidth,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        AppText(
                          AppStrings.of(context).settings_providers,
                          style: RivuletTokens.of(context).typeStyles.title,
                        ),
                        SizedBox(
                          height: RivuletSpacing.rowGap(
                            AdaptiveBehavior.formFactorOf(context),
                          ),
                        ),
                        FutureBuilder<List<UiProviderAccount>>(
                          future: _accounts,
                          builder: (context, snapshot) {
                            if (snapshot.hasError) {
                              return AppText(
                                '${snapshot.error}',
                                style: RivuletTokens.of(context).typeStyles.body
                                    .copyWith(
                                      color: RivuletTokens.of(context)
                                          .colors
                                          .danger,
                                    ),
                              );
                            }
                            if (!snapshot.hasData) {
                              return const Center(child: OrbLoader.medium());
                            }
                            final accounts = [...snapshot.data!]
                              ..sort(
                                (a, b) =>
                                    (a.free ? 0 : 1).compareTo(b.free ? 0 : 1),
                              );
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final account in accounts)
                                  Padding(
                                    padding: const EdgeInsets.only(
                                      bottom: RivuletSpacing.s8,
                                    ),
                                    child: _ProviderCard(
                                      account: account,
                                      onLogin: () => _login(account),
                                      onLogout: () => _logout(account),
                                      onDomain:
                                          account.domain == null ||
                                              widget.onDomain == null
                                          ? null
                                          : () => _domain(account),
                                      onBuy: account.buyUrl == null
                                          ? null
                                          : () => openBuyLink(
                                              context,
                                              name: account.name,
                                              url: account.buyUrl!,
                                              onBuy: widget.onBuy,
                                              asQr: widget.buyAsQr,
                                            ),
                                    ),
                                  ),
                              ],
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const PageBackButton(),
          ],
        ),
      ),
    );
  }
}

class _ProviderCard extends StatelessWidget {
  const _ProviderCard({
    required this.account,
    required this.onLogin,
    required this.onLogout,
    required this.onBuy,
    required this.onDomain,
  });

  final VoidCallback? onDomain;
  final UiProviderAccount account;
  final VoidCallback onLogin;
  final VoidCallback onLogout;
  final VoidCallback? onBuy;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final styles = tokens.typeStyles;
    final login = _ProvidersScreenState._effectiveLogin(account);
    final status = switch (login) {
      UiProviderLogin.none => AppStrings.of(context).providers_noAccount,
      UiProviderLogin.unavailable => AppStrings.of(
        context,
      ).providers_unavailable,
      _ =>
        account.loggedIn
            ? AppStrings.of(context).providers_signedIn
            : AppStrings.of(context).providers_signedOut,
    };
    return TintedSurface(
      key: ValueKey<String>('provider-card-${account.id}'),
      radius: RivuletRadius.medium,
      padding: const EdgeInsets.all(RivuletSpacing.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Flexible(child: AppText(account.name, style: styles.headline)),
              if (account.free) ...<Widget>[
                const SizedBox(width: RivuletSpacing.s8),
                TintedSurface(
                  key: ValueKey<String>('provider-free-${account.id}'),
                  radius: RivuletRadius.xs,
                  padding: const EdgeInsets.symmetric(
                    horizontal: RivuletSpacing.s8,
                    vertical: RivuletSpacing.s4,
                  ),
                  child: AppText(
                    AppStrings.of(context).providers_free,
                    style: styles.caption.copyWith(
                      fontWeight: FontWeight.w600,
                      color: tokens.colors.accent,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: RivuletSpacing.s4),
          AppText(status, style: styles.caption),
          if (account.domain != null) ...<Widget>[
            const SizedBox(height: RivuletSpacing.s8),
            Row(
              key: ValueKey<String>('provider-domain-${account.id}'),
              children: <Widget>[
                if (onDomain != null)
                  AppChip(
                    key: ValueKey<String>('provider-domain-edit-${account.id}'),
                    icon: PhosphorIconsRegular.globe,
                    label: AppStrings.of(context).domain_change,
                    onActivate: onDomain,
                  ),
              ],
            ),
          ],
          if (!account.free) ...<Widget>[
            const SizedBox(height: RivuletSpacing.s16),
            Wrap(
              spacing: RivuletSpacing.s8,
              runSpacing: RivuletSpacing.s8,
              children: <Widget>[
                if (login == UiProviderLogin.apiKey)
                  AppChip(
                    key: ValueKey<String>('provider-login-${account.id}'),
                    icon: PhosphorIconsRegular.key,
                    label: AppStrings.of(context).providers_changeApiKey,
                    onActivate: onLogin,
                  )
                else if (login == UiProviderLogin.credentials ||
                    login == UiProviderLogin.captcha ||
                    login == UiProviderLogin.qr)
                  account.loggedIn
                      ? AppChip(
                          key: ValueKey<String>(
                            'provider-logout-${account.id}',
                          ),
                          icon: PhosphorIconsRegular.signOut,
                          label: AppStrings.of(context).providers_signOut,
                          onActivate: onLogout,
                        )
                      : AppChip(
                          key: ValueKey<String>('provider-login-${account.id}'),
                          icon: login == UiProviderLogin.qr
                              ? PhosphorIconsRegular.qrCode
                              : PhosphorIconsRegular.signIn,
                          label: login == UiProviderLogin.qr
                              ? AppStrings.of(context).providers_signInQr
                              : AppStrings.of(context).providers_signIn,
                          onActivate: onLogin,
                        ),
                if (onBuy != null && !account.loggedIn)
                  BuyButton(
                    signUp: account.signUp,
                    key: ValueKey<String>('provider-buy-${account.id}'),
                    onActivate: onBuy,
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _CredentialsDialog extends StatefulWidget {
  const _CredentialsDialog({
    required this.name,
    required this.submit,
    this.keyOnly = false,
  });

  final String name;
  final bool keyOnly;
  final Future<String?> Function(String user, String password) submit;

  @override
  State<_CredentialsDialog> createState() => _CredentialsDialogState();
}

class _CredentialsDialogState extends State<_CredentialsDialog> {
  final _user = TextEditingController();
  final _password = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _user.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    try {
      error = await widget.submit(_user.text.trim(), _password.text);
    } on Object catch (failure) {
      error = '$failure';
    }
    if (!mounted) return;
    if (error == null) {
      Navigator.pop(context, true);
      return;
    }
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final styles = RivuletTokens.of(context).typeStyles;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppText(
          AppStrings.of(context).providers_signInTo(widget.name),
          style: styles.title,
        ),
        const SizedBox(height: RivuletSpacing.s24),
        AppText(
          widget.keyOnly
              ? AppStrings.of(context).providers_apiKey
              : AppStrings.of(context).providers_username,
          style: styles.label,
        ),
        const SizedBox(height: RivuletSpacing.s8),
        AppTextField(
          key: const ValueKey<String>('provider-user'),
          controller: _user,
          hint: widget.keyOnly
              ? AppStrings.of(context).providers_apiKey
              : AppStrings.of(context).providers_username,
          icon: widget.keyOnly
              ? PhosphorIconsRegular.key
              : PhosphorIconsRegular.user,
          autofocus: true,
          errorText: widget.keyOnly ? _error : null,
          onSubmitted: widget.keyOnly ? (_) => _submit() : null,
        ),
        if (!widget.keyOnly) ...[
          const SizedBox(height: RivuletSpacing.s16),
          AppText(
            AppStrings.of(context).providers_password,
            style: styles.label,
          ),
          const SizedBox(height: RivuletSpacing.s8),
          AppTextField(
            key: const ValueKey<String>('provider-password'),
            controller: _password,
            hint: AppStrings.of(context).providers_password,
            icon: PhosphorIconsRegular.lock,
            obscureText: true,
            errorText: _error,
            onSubmitted: (_) => _submit(),
          ),
        ],
        const SizedBox(height: RivuletSpacing.s24),
        if (_busy) ...[
          const Center(child: OrbLoader.small()),
          const SizedBox(height: RivuletSpacing.s8),
        ],
        Wrap(
          alignment: WrapAlignment.end,
          spacing: RivuletSpacing.s8,
          runSpacing: RivuletSpacing.s8,
          children: [
            AppButton.secondary(
              label: AppStrings.of(context).common_cancel,
              onActivate: () => Navigator.pop(context, false),
            ),
            AppButton.primary(
              key: const ValueKey<String>('provider-submit'),
              label: _busy
                  ? AppStrings.of(context).providers_signingIn
                  : AppStrings.of(context).providers_signIn,
              onActivate: _busy ? null : _submit,
            ),
          ],
        ),
      ],
    );
  }
}

class _Film2MediaLoginDialog extends StatefulWidget {
  const _Film2MediaLoginDialog({
    required this.name,
    required this.start,
    required this.submit,
  });

  final String name;
  final Future<Uint8List> Function() start;
  final Future<String?> Function(String user, String password, String captcha)
  submit;

  @override
  State<_Film2MediaLoginDialog> createState() => _Film2MediaLoginDialogState();
}

class _Film2MediaLoginDialogState extends State<_Film2MediaLoginDialog> {
  final _user = TextEditingController();
  final _password = TextEditingController();
  final _captcha = TextEditingController();
  Uint8List? _image;
  String? _error;
  bool _loadingImage = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _user.dispose();
    _password.dispose();
    _captcha.dispose();
    super.dispose();
  }

  Future<void> _refresh({String? previousError}) async {
    if (!mounted || _loadingImage) return;
    setState(() {
      _loadingImage = true;
      _image = null;
      _error = previousError;
      _captcha.clear();
    });
    try {
      final image = await widget.start();
      if (mounted) setState(() => _image = image);
    } on Object {
      if (mounted) {
        setState(() => _error = 'Could not load CAPTCHA. Try again.');
      }
    } finally {
      if (mounted) setState(() => _loadingImage = false);
    }
  }

  Future<void> _submit() async {
    if (_busy || _loadingImage || _image == null) return;
    if (_user.text.trim().isEmpty ||
        _password.text.isEmpty ||
        _captcha.text.trim().isEmpty) {
      setState(() => _error = 'Enter your username, password, and CAPTCHA.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    try {
      error = await widget.submit(
        _user.text.trim(),
        _password.text,
        _captcha.text.trim(),
      );
    } on Object {
      error = 'Sign-in failed. Refresh the CAPTCHA and try again.';
    }
    if (!mounted) return;
    if (error == null) {
      Navigator.pop(context, true);
    } else {
      setState(() {
        _busy = false;
      });
      await _refresh(previousError: error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final styles = RivuletTokens.of(context).typeStyles;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppText(strings.providers_signInTo(widget.name), style: styles.title),
        const SizedBox(height: RivuletSpacing.s16),
        AppTextField(
          key: const ValueKey<String>('film2media-user'),
          controller: _user,
          hint: strings.providers_username,
          icon: PhosphorIconsRegular.user,
          autofocus: true,
        ),
        const SizedBox(height: RivuletSpacing.s12),
        AppTextField(
          key: const ValueKey<String>('film2media-password'),
          controller: _password,
          hint: strings.providers_password,
          icon: PhosphorIconsRegular.lock,
          obscureText: true,
        ),
        const SizedBox(height: RivuletSpacing.s16),
        AppText(strings.providers_captcha, style: styles.label),
        const SizedBox(height: RivuletSpacing.s8),
        SizedBox(
          height: 72,
          child: Center(
            child: _loadingImage
                ? const OrbLoader.small()
                : _image == null
                ? AppText(_error ?? '')
                : Image.memory(_image!, fit: BoxFit.contain),
          ),
        ),
        Align(
          alignment: Alignment.centerRight,
          child: AppButton.secondary(
            label: strings.providers_refreshCaptcha,
            onActivate: _loadingImage || _busy ? null : _refresh,
          ),
        ),
        AppTextField(
          key: const ValueKey<String>('film2media-captcha'),
          controller: _captcha,
          hint: strings.providers_captcha,
          icon: PhosphorIconsRegular.shieldCheck,
          errorText: _error,
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: RivuletSpacing.s16),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: RivuletSpacing.s8,
          children: [
            AppButton.secondary(
              label: strings.common_cancel,
              onActivate: () => Navigator.pop(context, false),
            ),
            AppButton.primary(
              key: const ValueKey<String>('film2media-submit'),
              label: _busy
                  ? strings.providers_signingIn
                  : strings.providers_signIn,
              onActivate: _busy || _loadingImage || _image == null
                  ? null
                  : _submit,
            ),
          ],
        ),
      ],
    );
  }
}

class _QrDialog extends StatefulWidget {
  const _QrDialog({
    required this.name,
    required this.start,
    required this.poll,
    required this.onCopy,
    required this.onOpen,
  });

  final String name;
  final Future<UiQrLogin> Function() start;
  final Future<bool> Function(UiQrLogin login) poll;
  final Future<void> Function(String text) onCopy;

  /// Opens the link in the browser; null where there is none (tvOS).
  final Future<void> Function(Uri url)? onOpen;

  @override
  State<_QrDialog> createState() => _QrDialogState();
}

class _QrDialogState extends State<_QrDialog> with WidgetsBindingObserver {
  final FocusNode _cancelNode = FocusNode(debugLabel: 'qr-cancel');
  final FocusNode _newCodeNode = FocusNode(debugLabel: 'qr-new-code');
  UiQrLogin? _login;
  String? _error;
  Timer? _timer;
  bool _polling = false;
  bool _dismissed = false;
  DateTime? _deadline;
  int _failures = 0;

  /// Polls that fail this many times in a row stop the dialog: a lone failure is normal when the app was in
  /// the background (iOS closes its sockets while the viewer approves on another device).
  static const _maxFailures = 3;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_begin());
    _focusCancelIfNeeded();
  }

  void _focusCancelIfNeeded() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _dismissed) return;
      final scope = _cancelNode.enclosingScope;
      final primary = FocusManager.instance.primaryFocus;
      final insideDialog =
          scope != null &&
          primary != null &&
          primary != scope &&
          scope.descendants.contains(primary);
      if (!insideDialog &&
          _cancelNode.context != null &&
          _cancelNode.canRequestFocus) {
        _cancelNode.requestFocus();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from approving elsewhere: ask at once instead of waiting for the next tick.
    if (state == AppLifecycleState.resumed) unawaited(_pollOnce());
  }

  Future<void> _begin() async {
    _timer?.cancel();
    _login?.onCancel?.call();
    setState(() {
      _login = null;
      _error = null;
    });
    _focusCancelIfNeeded();
    _failures = 0;
    try {
      final login = await widget.start();
      if (!mounted || _dismissed) {
        login.onCancel?.call();
        return;
      }
      setState(() => _login = login);
      _deadline = DateTime.now().add(login.expiresIn);
      _timer = Timer.periodic(login.pollEvery, (_) => unawaited(_pollOnce()));
    } on Object catch (error) {
      if (mounted) setState(() => _error = _errorText(error));
    }
  }

  Future<void> _pollOnce() async {
    final login = _login;
    final deadline = _deadline;
    if (_polling ||
        !mounted ||
        login == null ||
        deadline == null ||
        _error != null ||
        _dismissed) {
      return;
    }
    if (DateTime.now().isAfter(deadline)) {
      _timer?.cancel();
      setState(() => _error = AppStrings.of(context).providers_codeExpired);
      return;
    }
    _polling = true;
    try {
      final done = await widget.poll(login);
      if (_dismissed || !identical(login, _login)) return;
      _failures = 0;
      if (done && mounted) {
        _timer?.cancel();
        Navigator.pop(context, true);
      }
    } on Object catch (error) {
      if (_dismissed || !identical(login, _login)) return;
      // A clear sign-in failure from the provider is final; only transient errors are retried.
      final definitive =
          error is ProviderFailure && error.code == 'provider.auth_required';
      if (definitive || ++_failures >= _maxFailures) {
        _timer?.cancel();
        if (mounted) setState(() => _error = _errorText(error));
      }
    } finally {
      _polling = false;
    }
  }

  /// The provider's own message when it gave one.
  static String _errorText(Object error) =>
      error is ProviderFailure ? error.message : '$error';

  void _dismiss({bool approved = false}) {
    if (_dismissed) return;
    _dismissed = true;
    _timer?.cancel();
    if (!approved) _login?.onCancel?.call();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dismiss();
    _cancelNode.dispose();
    _newCodeNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope<bool>(
    onPopInvokedWithResult: (popped, result) {
      if (popped) _dismiss(approved: result == true);
    },
    child: _content(context),
  );

  Widget _content(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final styles = tokens.typeStyles;
    final login = _login;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppText(
          AppStrings.of(context).providers_signInTo(widget.name),
          style: styles.title,
        ),
        const SizedBox(height: RivuletSpacing.s24),
        if (login != null) ...[
          Center(
            child: QrImageView(
              key: const ValueKey<String>('provider-qr'),
              data: login.url.toString(),
              size: 240,
              backgroundColor: tokens.colors.textPrimary,
              eyeStyle: QrEyeStyle(color: tokens.colors.onAccent),
              dataModuleStyle: QrDataModuleStyle(color: tokens.colors.onAccent),
            ),
          ),
          const SizedBox(height: RivuletSpacing.s16),
          AppText(
            AppStrings.of(context)
                .providers_scanInstructions(widget.name, login.url.toString()),
            style: styles.body.copyWith(color: tokens.colors.textSecondary),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: RivuletSpacing.s8),
          ExcludeFocus(
            child: SelectableText(
              login.code,
              style: styles.headline,
              textAlign: TextAlign.center,
            ),
          ),
          const SizedBox(height: RivuletSpacing.s16),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: RivuletSpacing.s8,
            runSpacing: RivuletSpacing.s8,
            children: [
              AppButton.secondary(
                key: const ValueKey<String>('qr-copy-link'),
                label: AppStrings.of(context).providers_copyLink,
                onActivate: () async {
                  final strings = AppStrings.of(context);
                  await widget.onCopy(login.url.toString());
                  if (context.mounted) {
                    showAppToast(
                      context,
                      PhosphorIconsRegular.copy,
                      strings.providers_linkCopied,
                    );
                  }
                },
              ),
              if (widget.onOpen case final open?)
                AppButton.secondary(
                  key: const ValueKey<String>('qr-open-link'),
                  label: AppStrings.of(context).providers_openInBrowser,
                  onActivate: () => open(login.url),
                ),
            ],
          ),
        ] else if (_error == null)
          const Padding(
            padding: EdgeInsets.all(RivuletSpacing.s16),
            child: OrbLoader.medium(),
          ),
        if (_error case final error?) ...[
          const SizedBox(height: RivuletSpacing.s8),
          AppText(
            error,
            style: styles.caption.copyWith(color: tokens.colors.danger),
          ),
        ],
        const SizedBox(height: RivuletSpacing.s24),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: RivuletSpacing.s8,
          runSpacing: RivuletSpacing.s8,
          children: [
            AppButton.secondary(
              key: const ValueKey<String>('qr-cancel'),
              focusNode: _cancelNode,
              autofocus: true,
              label: AppStrings.of(context).common_cancel,
              onActivate: () => Navigator.pop(context, false),
            ),
            if (_error != null)
              AppButton.primary(
                key: const ValueKey<String>('qr-new-code'),
                focusNode: _newCodeNode,
                label: AppStrings.of(context).providers_newCode,
                onActivate: _begin,
              ),
          ],
        ),
      ],
    );
  }
}

/// Opens a provider's buy page in the browser, or as a QR code where there is none (tvOS).
Future<void> openBuyLink(
  BuildContext context, {
  required String name,
  required Uri url,
  required Future<void> Function(Uri url) onBuy,
  required bool asQr,
}) => asQr
    ? showAppDialog<void>(
        context: context,
        builder: (_) => _LinkQrDialog(name: name, url: url),
      )
    : onBuy(url);

/// A link shown as a QR code and a short URL, for platforms that cannot open a browser.
class _LinkQrDialog extends StatelessWidget {
  const _LinkQrDialog({required this.name, required this.url});

  final String name;
  final Uri url;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final styles = tokens.typeStyles;
    final short = '${url.host}${url.path == '/' ? '' : url.path}';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppText(
          '${AppStrings.of(context).providers_buy}: $name',
          style: styles.title,
        ),
        const SizedBox(height: RivuletSpacing.s24),
        Center(
          child: QrImageView(
            key: const ValueKey<String>('link-qr'),
            data: url.toString(),
            size: 240,
            backgroundColor: tokens.colors.textPrimary,
            eyeStyle: QrEyeStyle(color: tokens.colors.onAccent),
            dataModuleStyle: QrDataModuleStyle(color: tokens.colors.onAccent),
          ),
        ),
        const SizedBox(height: RivuletSpacing.s16),
        AppText(
          short,
          key: const ValueKey<String>('link-short-url'),
          style: styles.headline,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: RivuletSpacing.s24),
        Align(
          alignment: Alignment.centerRight,
          child: AppButton.primary(
            key: const ValueKey<String>('link-qr-cancel'),
            label: AppStrings.of(context).common_cancel,
            autofocus: true,
            onActivate: () => Navigator.pop(context),
          ),
        ),
      ],
    );
  }
}
