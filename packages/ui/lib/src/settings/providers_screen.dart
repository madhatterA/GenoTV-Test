import '../l10n_gen/app_strings.dart';
import '../l10n/app_text.dart';
import '../l10n/formatters.dart';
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

  /// Two-step login: username/password, then masked mobile-number check.
  twoStepMobile,

  /// A single personal API key.
  apiKey,

  /// Scan a code with a device already signed in.
  qr,

  /// The provider sells accounts but the app cannot sign in to it yet.
  unavailable,
}

/// Real-time health badge for a content provider shown in Settings → Providers.
enum UiProviderHealthStatus {
  healthy,
  viaProxy,
  rateLimited,
  signInNeeded,
  unreachable,
}

/// Live diagnostics snapshot for one provider (rolling latency, route, cache).
class UiProviderDiagnostics {
  const UiProviderDiagnostics({
    required this.status,
    this.latencyMs,
    this.viaProxy = false,
    this.cacheHits = 0,
  });

  final UiProviderHealthStatus status;
  final int? latencyMs;
  final bool viaProxy;
  final int cacheHits;
}

/// Optional ambient scope supplying per-provider live diagnostics to
/// [ProvidersScreen] without changing existing account-loader signatures.
class ProviderDiagnosticsScope extends InheritedWidget {
  const ProviderDiagnosticsScope({
    required this.diagnostics,
    required super.child,
    super.key,
  });

  final Map<String, UiProviderDiagnostics> Function() diagnostics;

  static Map<String, UiProviderDiagnostics> of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ProviderDiagnosticsScope>()
          ?.diagnostics() ??
      const <String, UiProviderDiagnostics>{};

  @override
  bool updateShouldNotify(ProviderDiagnosticsScope oldWidget) =>
      oldWidget.diagnostics != diagnostics;
}

class UiProviderAccount {
  const UiProviderAccount({
    required this.id,
    required this.name,
    this.subtitle,
    this.login = UiProviderLogin.none,
    this.buyUrl,
    this.loggedIn = false,
    this.hasBuiltInKey = false,
    this.domain,
    this.domainCustom = false,
    this.signUp = false,
    this.diagnostics,
  });

  final String id;
  final String name;

  /// Optional secondary line (e.g. alternate brand name and active domain).
  final String? subtitle;
  final UiProviderLogin login;

  /// The provider's own page for buying an account.
  final Uri? buyUrl;
  final bool loggedIn;

  /// True for API-key providers that work with a built-in key when no custom override is saved.
  final bool hasBuiltInKey;

  /// The link is for signing up to a free account, not buying one.
  final bool signUp;

  /// The provider's main API domain in use (null: this provider has none).
  final String? domain;
  final bool domainCustom;

  /// Optional real-time health, latency, route, and cache-hit diagnostics.
  final UiProviderDiagnostics? diagnostics;

  bool get free => login == UiProviderLogin.none;

  UiProviderAccount copyWith({bool? loggedIn}) => UiProviderAccount(
    id: id,
    name: name,
    subtitle: subtitle,
    login: login,
    buyUrl: buyUrl,
    loggedIn: loggedIn ?? this.loggedIn,
    hasBuiltInKey: hasBuiltInKey,
    domain: domain,
    domainCustom: domainCustom,
    signUp: signUp,
    diagnostics: diagnostics,
  );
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

/// Challenge returned after step 1 of a two-step mobile verification login.
class UiMobileChallenge {
  const UiMobileChallenge({
    required this.maskedHint,
    required this.placeholder,
  });

  final String maskedHint;
  final String placeholder;
}

/// Settings → Providers: every provider, free ones first with a Free tag;
/// the others with sign-in and a Buy link (owner 2026-10-10).
class ProvidersScreen extends StatefulWidget {
  const ProvidersScreen({
    required this.load,
    this.loadInitial,
    this.verifySessions,
    required this.onCredentials,
    this.onStartCaptcha,
    this.onSubmitCaptcha,
    this.onStartTwoStepMobile,
    this.onSubmitTwoStepMobile,
    this.onCancelTwoStepMobile,
    required this.onStartQr,
    required this.onPollQr,
    required this.onLogout,
    required this.onBuy,
    this.buyAsQr = false,
    this.copyLink,
    this.onDomain,
    this.initialProviderId,
    super.key,
  });

  /// Optional provider ID to scroll to, highlight, and auto-open its login
  /// dialog when navigating from a title's source screen.
  final String? initialProviderId;

  /// Saves a provider's domain (null/empty = built-in); returns an error
  /// message, or null when saved.
  final Future<String?> Function(String id, String? raw)? onDomain;

  final Future<List<UiProviderAccount>> Function() load;

  /// Optional fast synchronous snapshot used to render immediately without
  /// waiting on [load] or live network session checks.
  final List<UiProviderAccount> Function()? loadInitial;

  /// Optional per-provider background session checks run asynchronously in
  /// parallel after the initial render; updates only cards whose status changes.
  final Map<String, Future<bool> Function()>? verifySessions;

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
  final Future<UiMobileChallenge> Function(
    String id,
    String user,
    String password,
  )?
  onStartTwoStepMobile;
  final Future<String?> Function(String id, String mobile)?
  onSubmitTwoStepMobile;
  final void Function(String id)? onCancelTwoStepMobile;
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
  List<UiProviderAccount>? _items;
  Object? _loadError;
  int _loadGeneration = 0;
  final Map<String, int> _statusEpoch = <String, int>{};
  final Map<String, GlobalKey> _cardKeys = <String, GlobalKey>{};
  bool _didHandleInitialProvider = false;

  @override
  void initState() {
    super.initState();
    final local = widget.loadInitial;
    if (local != null) {
      _items = List<UiProviderAccount>.of(local());
      _startBackgroundVerification();
    } else {
      _reload();
    }
  }

  void _reload() {
    final generation = ++_loadGeneration;
    if (_loadError != null && mounted) {
      setState(() => _loadError = null);
    }
    unawaited(
      Future<List<UiProviderAccount>>.sync(widget.load).then(
        (accounts) {
          if (!mounted || generation != _loadGeneration) return;
          setState(() {
            _items = List<UiProviderAccount>.of(accounts);
            _loadError = null;
          });
        },
        onError: (Object error) {
          if (!mounted || generation != _loadGeneration) return;
          setState(() => _loadError = error);
        },
      ),
    );
  }

  void _startBackgroundVerification() {
    final checks = widget.verifySessions;
    if (checks == null || checks.isEmpty) return;
    for (final entry in checks.entries) {
      final id = entry.key;
      final epoch = _statusEpoch[id] ?? 0;
      unawaited(
        Future<bool>.sync(entry.value).then(
          (loggedIn) {
            if (!mounted || (_statusEpoch[id] ?? 0) != epoch) return;
            final items = _items;
            if (items == null) return;
            final idx = items.indexWhere((a) => a.id == id);
            if (idx == -1 || items[idx].loggedIn == loggedIn) return;
            setState(() {
              _items = <UiProviderAccount>[
                for (var i = 0; i < items.length; i++)
                  if (i == idx)
                    items[i].copyWith(loggedIn: loggedIn)
                  else
                    items[i],
              ];
            });
          },
          onError: (Object _) {
            // Keep the last known local state if background verification fails.
          },
        ),
      );
    }
  }

  void _applyLocalStatus(String id, bool loggedIn) {
    _statusEpoch[id] = (_statusEpoch[id] ?? 0) + 1;
    final items = _items;
    if (items == null) return;
    final idx = items.indexWhere((a) => a.id == id);
    if (idx == -1) return;
    if (items[idx].loggedIn == loggedIn) return;
    setState(() {
      _items = <UiProviderAccount>[
        for (var i = 0; i < items.length; i++)
          if (i == idx) items[i].copyWith(loggedIn: loggedIn) else items[i],
      ];
    });
  }

  GlobalKey _keyFor(String id) =>
      _cardKeys.putIfAbsent(id, () => GlobalKey(debugLabel: 'provider-card-$id'));

  void _handleInitialProviderIfNeeded(List<UiProviderAccount> accounts) {
    final targetId = widget.initialProviderId;
    if (targetId == null || _didHandleInitialProvider) return;
    _didHandleInitialProvider = true;
    final match = accounts.where((a) => a.id == targetId).firstOrNull;
    if (match == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final cardContext = _cardKeys[targetId]?.currentContext;
      if (cardContext != null) {
        unawaited(
          Scrollable.ensureVisible(
            cardContext,
            alignment: 0.25,
            duration: const Duration(milliseconds: 250),
          ),
        );
      }
      final login = _effectiveLogin(match);
      if (!match.loggedIn &&
          !match.free &&
          login != UiProviderLogin.unavailable) {
        unawaited(_login(match));
      }
    });
  }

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
    } else if (login == UiProviderLogin.twoStepMobile) {
      final start = widget.onStartTwoStepMobile;
      final submit = widget.onSubmitTwoStepMobile;
      if (start == null || submit == null) return;
      done = await showAppDialog<bool>(
        context: context,
        builder: (_) => _TwoStepMobileLoginDialog(
          providerId: account.id,
          name: account.name,
          subtitle: account.subtitle,
          start: (user, password) => start(account.id, user, password),
          submit: (mobile) => submit(account.id, mobile),
          onCancel: () => widget.onCancelTwoStepMobile?.call(account.id),
        ),
      );
    } else if (login == UiProviderLogin.captcha) {
      final start = widget.onStartCaptcha;
      final submit = widget.onSubmitCaptcha;
      if (start == null || submit == null) return;
      done = await showAppDialog<bool>(
        context: context,
        builder: (_) => _CaptchaLoginDialog(
          providerId: account.id,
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
    if (done == true && mounted) {
      if (_items != null) {
        _applyLocalStatus(account.id, true);
      } else {
        _reload();
      }
    }
  }

  Future<void> _domain(UiProviderAccount account) async {
    final saved = await showDomainDialog(
      context,
      title: '${account.name} - ${AppStrings.of(context).domain_label}',
      current: account.domain ?? '',
      save: (raw) => widget.onDomain!(account.id, raw),
    );
    if (saved == true && mounted) {
      _statusEpoch[account.id] = (_statusEpoch[account.id] ?? 0) + 1;
      final local = widget.loadInitial;
      if (local != null) {
        setState(() {
          _items = List<UiProviderAccount>.of(local());
        });
      } else {
        _reload();
      }
    }
  }

  Future<void> _logout(UiProviderAccount account) async {
    await widget.onLogout(account.id);
    if (!mounted) return;
    if (_items != null) {
      _applyLocalStatus(account.id, false);
    } else {
      _reload();
    }
  }

  @override
  Widget build(BuildContext context) {
    final sizes = AdaptiveBehavior.sizesOf(context);
    final gutter = RivuletSpacing.gutterOf(context);
    final items = _items;
    final loadError = _loadError;
    return AmbientBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            if (items == null && loadError == null)
              const SizedBox.expand(
                child: Center(child: OrbLoader.medium()),
              )
            else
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
                          if (items == null && loadError != null)
                            AppText(
                              '$loadError',
                              style: RivuletTokens.of(context).typeStyles.body
                                  .copyWith(
                                    color: RivuletTokens.of(context)
                                        .colors
                                        .danger,
                                  ),
                            )
                          else
                            Builder(
                              builder: (context) {
                                final scopedDiagnostics =
                                    ProviderDiagnosticsScope.of(context);
                                final accounts = [...items!]
                                  ..sort(
                                    (a, b) => (a.free ? 0 : 1)
                                        .compareTo(b.free ? 0 : 1),
                                  );
                                _handleInitialProviderIfNeeded(accounts);
                                return Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    for (final account in accounts)
                                      Padding(
                                        key: _keyFor(account.id),
                                        padding: const EdgeInsets.only(
                                          bottom: RivuletSpacing.s8,
                                        ),
                                        child: _ProviderCard(
                                          account: account,
                                          highlighted:
                                              account.id ==
                                              widget.initialProviderId,
                                          diagnostics:
                                              account.diagnostics ??
                                              scopedDiagnostics[account.id],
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
    this.highlighted = false,
    this.diagnostics,
  });

  final VoidCallback? onDomain;
  final UiProviderAccount account;
  final bool highlighted;
  final UiProviderDiagnostics? diagnostics;
  final VoidCallback onLogin;
  final VoidCallback onLogout;
  final VoidCallback? onBuy;

  static (String label, Color color) _healthBadge(
    UiProviderHealthStatus status,
    AppStrings strings,
    RivuletColors colors,
  ) => switch (status) {
    UiProviderHealthStatus.healthy => (
      strings.providers_healthHealthy,
      colors.success,
    ),
    UiProviderHealthStatus.viaProxy => (
      strings.providers_healthViaProxy,
      colors.accent,
    ),
    UiProviderHealthStatus.rateLimited => (
      strings.providers_healthRateLimited,
      colors.accent,
    ),
    UiProviderHealthStatus.signInNeeded => (
      strings.providers_healthSignInNeeded,
      colors.accent,
    ),
    UiProviderHealthStatus.unreachable => (
      strings.providers_healthUnreachable,
      colors.danger,
    ),
  };

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final styles = tokens.typeStyles;
    final strings = AppStrings.of(context);
    final login = _ProvidersScreenState._effectiveLogin(account);
    final status = switch (login) {
      UiProviderLogin.none => strings.providers_noAccount,
      UiProviderLogin.unavailable => strings.providers_unavailable,
      UiProviderLogin.apiKey when !account.loggedIn && account.hasBuiltInKey =>
        strings.providers_usingBuiltInKey,
      _ =>
        account.loggedIn
            ? strings.providers_signedIn
            : strings.providers_signedOut,
    };
    final diag = diagnostics;
    final health = diag == null
        ? null
        : _healthBadge(diag.status, strings, tokens.colors);
    final card = TintedSurface(
      key: ValueKey<String>('provider-card-${account.id}'),
      radius: RivuletRadius.medium,
      padding: const EdgeInsets.all(RivuletSpacing.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: RivuletSpacing.s8,
            runSpacing: RivuletSpacing.s4,
            children: <Widget>[
              AppText(
                account.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: styles.headline,
              ),
              if (account.free)
                TintedSurface(
                  key: ValueKey<String>('provider-free-${account.id}'),
                  radius: RivuletRadius.xs,
                  padding: const EdgeInsets.symmetric(
                    horizontal: RivuletSpacing.s8,
                    vertical: RivuletSpacing.s4,
                  ),
                  child: AppText(
                    strings.providers_free,
                    style: styles.caption.copyWith(
                      fontWeight: FontWeight.w600,
                      color: tokens.colors.accent,
                    ),
                  ),
                ),
              if (health != null)
                TintedSurface(
                  key: ValueKey<String>('provider-health-${account.id}'),
                  radius: RivuletRadius.xs,
                  padding: const EdgeInsets.symmetric(
                    horizontal: RivuletSpacing.s8,
                    vertical: RivuletSpacing.s4,
                  ),
                  child: AppText(
                    health.$1,
                    style: styles.caption.copyWith(
                      fontWeight: FontWeight.w600,
                      color: health.$2,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: RivuletSpacing.s4),
          if (account.subtitle != null &&
              account.subtitle!.isNotEmpty) ...<Widget>[
            AppText(
              account.subtitle!,
              key: ValueKey<String>('provider-subtitle-${account.id}'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: styles.caption.copyWith(
                color: tokens.colors.textSecondary,
              ),
            ),
            const SizedBox(height: RivuletSpacing.s4),
          ],
          AppText(status, style: styles.caption),
          if (diag != null) ...<Widget>[
            const SizedBox(height: RivuletSpacing.s4),
            Wrap(
              key: ValueKey<String>('provider-metrics-${account.id}'),
              spacing: RivuletSpacing.s12,
              runSpacing: RivuletSpacing.s4,
              children: <Widget>[
                AppText(
                  diag.viaProxy
                      ? strings.providers_routeProxy
                      : strings.providers_routeDirect,
                  key: ValueKey<String>('provider-route-${account.id}'),
                  style: styles.caption.copyWith(
                    color: tokens.colors.textSecondary,
                  ),
                ),
                if (diag.latencyMs != null)
                  AppText(
                    strings.providers_latencyMs(
                      formatCount(context, diag.latencyMs!),
                    ),
                    key: ValueKey<String>('provider-latency-${account.id}'),
                    style: styles.caption.copyWith(
                      color: tokens.colors.textSecondary,
                    ),
                  ),
              ],
            ),
          ],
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
                if (login == UiProviderLogin.apiKey) ...<Widget>[
                  AppChip(
                    key: ValueKey<String>('provider-login-${account.id}'),
                    icon: PhosphorIconsRegular.key,
                    label: AppStrings.of(context).providers_changeApiKey,
                    onActivate: onLogin,
                  ),
                  if (account.loggedIn && account.hasBuiltInKey)
                    AppChip(
                      key: ValueKey<String>('provider-logout-${account.id}'),
                      icon: PhosphorIconsRegular.signOut,
                      label: AppStrings.of(context).providers_signOut,
                      onActivate: onLogout,
                    ),
                ]
                else if (login == UiProviderLogin.credentials ||
                    login == UiProviderLogin.captcha ||
                    login == UiProviderLogin.twoStepMobile ||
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
    if (!highlighted) return card;
    return DecoratedBox(
      key: ValueKey<String>('provider-card-highlight-${account.id}'),
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(RivuletRadius.medium),
        border: Border.all(color: tokens.colors.accent, width: 1.5),
      ),
      child: card,
    );
  }
}

class _LoginInProgressBanner extends StatelessWidget {
  const _LoginInProgressBanner();

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    return Row(
      key: const ValueKey<String>('provider-login-progress'),
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        const OrbLoader.small(),
        const SizedBox(width: RivuletSpacing.s12),
        Flexible(
          child: AppText(
            AppStrings.of(context).providers_loggingInPleaseWait,
            style: tokens.typeStyles.body.copyWith(
              color: tokens.colors.textSecondary,
            ),
          ),
        ),
      ],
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
          enabled: !_busy,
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
            enabled: !_busy,
            errorText: _error,
            onSubmitted: (_) => _submit(),
          ),
        ],
        const SizedBox(height: RivuletSpacing.s24),
        if (_busy) ...[
          const Center(child: _LoginInProgressBanner()),
          const SizedBox(height: RivuletSpacing.s12),
        ],
        Wrap(
          alignment: WrapAlignment.end,
          spacing: RivuletSpacing.s8,
          runSpacing: RivuletSpacing.s8,
          children: [
            AppButton.secondary(
              label: AppStrings.of(context).common_cancel,
              onActivate: _busy ? null : () => Navigator.pop(context, false),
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

class _CaptchaLoginDialog extends StatefulWidget {
  const _CaptchaLoginDialog({
    required this.providerId,
    required this.name,
    required this.start,
    required this.submit,
  });

  final String providerId;
  final String name;
  final Future<Uint8List> Function() start;
  final Future<String?> Function(String user, String password, String captcha)
  submit;

  @override
  State<_CaptchaLoginDialog> createState() => _CaptchaLoginDialogState();
}

class _CaptchaLoginDialogState extends State<_CaptchaLoginDialog> {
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
        setState(
          () => _error = AppStrings.of(context).providers_captchaLoadFailed,
        );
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
      setState(
        () => _error = AppStrings.of(context).providers_captchaMissingFields,
      );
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
      if (mounted) {
        error = AppStrings.of(context).providers_captchaSignInFailed;
      }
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
    final tokens = RivuletTokens.of(context);
    final styles = tokens.typeStyles;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppText(strings.providers_signInTo(widget.name), style: styles.title),
        if (widget.providerId == 'valamovie') ...[
          const SizedBox(height: RivuletSpacing.s12),
          Container(
            key: const ValueKey<String>('valamovie-single-session-note'),
            padding: const EdgeInsets.all(RivuletSpacing.s12),
            decoration: BoxDecoration(
              color: tokens.colors.accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: tokens.colors.accent.withValues(alpha: 0.45),
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  PhosphorIconsRegular.warningCircle,
                  size: 18,
                  color: tokens.colors.accent,
                ),
                const SizedBox(width: RivuletSpacing.s8),
                Expanded(
                  child: AppText(
                    strings.providers_valaMovieSingleSessionNote,
                    style: styles.body.copyWith(
                      color: tokens.colors.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: RivuletSpacing.s16),
        AppTextField(
          key: ValueKey<String>('${widget.providerId}-user'),
          controller: _user,
          hint: strings.providers_username,
          icon: PhosphorIconsRegular.user,
          autofocus: true,
          enabled: !_busy,
        ),
        const SizedBox(height: RivuletSpacing.s12),
        AppTextField(
          key: ValueKey<String>('${widget.providerId}-password'),
          controller: _password,
          hint: strings.providers_password,
          icon: PhosphorIconsRegular.lock,
          obscureText: true,
          enabled: !_busy,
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
          key: ValueKey<String>('${widget.providerId}-captcha'),
          controller: _captcha,
          hint: strings.providers_captcha,
          icon: PhosphorIconsRegular.shieldCheck,
          enabled: !_busy,
          errorText: _error,
          onSubmitted: (_) => _submit(),
        ),
        if (_busy) ...[
          const SizedBox(height: RivuletSpacing.s12),
          const Center(child: _LoginInProgressBanner()),
        ],
        const SizedBox(height: RivuletSpacing.s16),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: RivuletSpacing.s8,
          children: [
            AppButton.secondary(
              label: strings.common_cancel,
              onActivate: _busy ? null : () => Navigator.pop(context, false),
            ),
            AppButton.primary(
              key: ValueKey<String>('${widget.providerId}-submit'),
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
              eyeStyle: QrEyeStyle(color: tokens.colors.bgBase),
              dataModuleStyle: QrDataModuleStyle(color: tokens.colors.bgBase),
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
            child: Center(child: OrbLoader.medium()),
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
            eyeStyle: QrEyeStyle(color: tokens.colors.bgBase),
            dataModuleStyle: QrDataModuleStyle(color: tokens.colors.bgBase),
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

/// Two-step sign-in dialog: step 1 collects username/email + password, step 2
/// displays the server's masked mobile hint and asks for the full mobile number.
class _TwoStepMobileLoginDialog extends StatefulWidget {
  const _TwoStepMobileLoginDialog({
    required this.providerId,
    required this.name,
    this.subtitle,
    required this.start,
    required this.submit,
    this.onCancel,
  });

  final String providerId;
  final String name;
  final String? subtitle;
  final Future<UiMobileChallenge> Function(String user, String password) start;
  final Future<String?> Function(String mobile) submit;
  final VoidCallback? onCancel;

  @override
  State<_TwoStepMobileLoginDialog> createState() =>
      _TwoStepMobileLoginDialogState();
}

class _TwoStepMobileLoginDialogState extends State<_TwoStepMobileLoginDialog> {
  final TextEditingController _userController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  final TextEditingController _mobileController = TextEditingController();

  UiMobileChallenge? _challenge;
  String? _error;
  bool _busy = false;
  bool _completed = false;

  @override
  void dispose() {
    if (!_completed) {
      widget.onCancel?.call();
    }
    _userController.dispose();
    _passwordController.dispose();
    _mobileController.dispose();
    super.dispose();
  }

  Future<void> _submitStep1() async {
    if (_busy) return;
    final user = _userController.text.trim();
    final password = _passwordController.text;
    if (user.isEmpty || password.isEmpty) {
      setState(() => _error = 'Enter your username/email and password.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final challenge = await widget.start(user, password);
      if (!mounted) return;
      setState(() {
        _challenge = challenge;
        _mobileController.clear();
        _busy = false;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = error is ProviderFailure ? error.message : '$error';
      });
    }
  }

  Future<void> _submitStep2() async {
    if (_busy) return;
    final mobile = _mobileController.text.trim();
    if (mobile.isEmpty) {
      setState(() => _error = 'Enter your full mobile number.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final error = await widget.submit(mobile);
      if (!mounted) return;
      if (error == null) {
        _completed = true;
        Navigator.pop(context, true);
        return;
      }
      setState(() {
        _busy = false;
        _challenge = null;
        _mobileController.clear();
        _error = error;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _challenge = null;
        _mobileController.clear();
        _error = error is ProviderFailure ? error.message : '$error';
      });
    }
  }

  void _backToStep1() {
    widget.onCancel?.call();
    setState(() {
      _challenge = null;
      _mobileController.clear();
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final styles = tokens.typeStyles;
    final strings = AppStrings.of(context);
    final challenge = _challenge;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppText(
          widget.name,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: styles.title,
        ),
        if (widget.subtitle != null &&
            widget.subtitle!.isNotEmpty) ...<Widget>[
          const SizedBox(height: RivuletSpacing.s4),
          AppText(
            widget.subtitle!,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: styles.caption.copyWith(color: tokens.colors.textSecondary),
          ),
        ],
        const SizedBox(height: RivuletSpacing.s16),
        if (challenge == null) ...<Widget>[
          AppTextField(
            fieldKey: ValueKey<String>('two-step-user-${widget.providerId}'),
            controller: _userController,
            hint: strings.providers_username,
            autofocus: true,
            enabled: !_busy,
            busy: _busy,
            onSubmitted: (_) => unawaited(_submitStep1()),
          ),
          const SizedBox(height: RivuletSpacing.s12),
          AppTextField(
            fieldKey: ValueKey<String>('two-step-password-${widget.providerId}'),
            controller: _passwordController,
            hint: strings.providers_password,
            obscureText: true,
            enabled: !_busy,
            busy: _busy,
            onSubmitted: (_) => unawaited(_submitStep1()),
          ),
        ] else ...<Widget>[
          AppText(
            challenge.maskedHint,
            key: ValueKey<String>('two-step-hint-${widget.providerId}'),
            style: styles.body.copyWith(color: tokens.colors.textSecondary),
          ),
          const SizedBox(height: RivuletSpacing.s12),
          AppTextField(
            fieldKey: ValueKey<String>('two-step-mobile-${widget.providerId}'),
            controller: _mobileController,
            hint: challenge.placeholder.isEmpty
                ? 'Mobile number (09xxxxxxxxx)'
                : 'Mobile number (${challenge.placeholder})',
            autofocus: true,
            enabled: !_busy,
            busy: _busy,
            onSubmitted: (_) => unawaited(_submitStep2()),
          ),
        ],
        if (_error != null) ...<Widget>[
          const SizedBox(height: RivuletSpacing.s12),
          AppText(
            _error!,
            key: ValueKey<String>('two-step-error-${widget.providerId}'),
            style: styles.caption.copyWith(color: tokens.colors.danger),
          ),
        ],
        if (_busy) ...<Widget>[
          const SizedBox(height: RivuletSpacing.s12),
          const Center(child: _LoginInProgressBanner()),
        ],
        const SizedBox(height: RivuletSpacing.s24),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: RivuletSpacing.s12,
          runSpacing: RivuletSpacing.s8,
          children: <Widget>[
            AppButton.secondary(
              key: ValueKey<String>('two-step-cancel-${widget.providerId}'),
              label: challenge == null ? strings.common_cancel : strings.common_back,
              onActivate: _busy
                  ? null
                  : (challenge == null
                        ? () => Navigator.pop(context, false)
                        : _backToStep1),
            ),
            AppButton.primary(
              key: ValueKey<String>('two-step-submit-${widget.providerId}'),
              label: challenge == null ? 'Continue' : strings.providers_signIn,
              onActivate: _busy
                  ? null
                  : (challenge == null
                        ? () => unawaited(_submitStep1())
                        : () => unawaited(_submitStep2())),
            ),
          ],
        ),
      ],
    );
  }
}
