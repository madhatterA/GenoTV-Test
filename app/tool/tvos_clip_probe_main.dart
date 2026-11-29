// Bisect probe for the tvOS Impeller clip-depth crash: --dart-define=SCENARIO=<name>.
import 'package:contracts/contracts.dart' show MediaItem, MediaKind;
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:ui/ui.dart';

const _scenario = String.fromEnvironment('SCENARIO', defaultValue: 'shell');

Widget _home(int rows) => HomeScreen(
  viewModel: HomeViewModel(
    firstDeferredSectionReady: true,
    secondDeferredSectionReady: true,
    rows: [
      for (var i = 0; i < rows; i++)
        HomeRow(
          title: 'Row $i',
          items: [
            for (var j = 0; j < 8; j++)
              MediaItem(id: 'i$i-$j', title: 'Item $i $j', kind: MediaKind.movie),
          ],
        ),
    ],
  ),
);

void main() {
  final Widget page = switch (_scenario) {
    'ambient' => const AmbientBackground(child: SizedBox.expand()),
    'glass' => Stack(children: [
      for (var i = 0; i < 7; i++)
        Positioned(left: 20.0 + i * 40, top: 20.0 + i * 30, child: Opacity(opacity: 0.9, child: SizedBox(width: 300, height: 120, child: GlassSurface(child: Text('g$i'))))),
    ]),
    'home1' => _home(1),
    'loading' => HomeScreen(viewModel: HomeViewModel(rows: const [], loadState: HomeLoadState.loading)),
    'home6' => _home(6),
    _ => _scenario.contains('loading') ? HomeScreen(viewModel: HomeViewModel(rows: const [], loadState: HomeLoadState.loading)) : _home(6),
  };
  runApp(
    MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: AppTheme.dark(tv: !_scenario.contains('phone')),
      builder: (_, child) => _scenario.contains('group') ? BackdropGroup(child: child!) : child!,
      home: AdaptiveBehavior(
        capabilities: _scenario.contains('phone') ? const PlatformCapabilities() : const PlatformCapabilities.directionalPad(),
        child: _scenario.contains('glass') || _scenario == 'ambient' ||  _scenario.endsWith('bare')
            ? page
            : AppShell(
                activeId: 'home',
                destinations: [
                  AppDestination(id: 'home', label: 'Home', icon: Icons.home, builder: (_) => page),
                ],
              ),
      ),
    ),
  );
}
