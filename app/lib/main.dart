import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'bootstrap/app_log.dart';
import 'features/access/grains_access_gate.dart';
import 'bootstrap/processing.dart';
import 'bootstrap/settings.dart';
import 'features/about/about_page.dart';
import 'features/editor/editor_page.dart';
import 'features/retouch/retouch_page.dart';
import 'features/history/history_entry_page.dart';
import 'features/history/history_page.dart';
import 'features/home/home_page.dart';
import 'features/models/download_banner.dart';
import 'features/models/models_page.dart';
import 'features/onboarding/onboarding_page.dart';
import 'features/presets/presets_page.dart';
import 'features/queue/queue_page.dart';
import 'features/report/report_page.dart';
import 'features/settings/settings_page.dart';
import 'features/storage/storage_page.dart';
import 'l10n/app_localizations.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // NFR-MEM-006: bound the decoded image cache (T1 value; tiers come with the benchmark, 0.2).
  PaintingBinding.instance.imageCache.maximumSizeBytes = 100 << 20;
  registerNativeLicenses();
  AppLog.installErrorHandlers();
  ProcessingActions.install();
  runApp(const ProviderScope(child: GrainsAccessGate(child: RefocalApp())));
}

final _router = GoRouter(
  routes: [
    GoRoute(path: '/', builder: (_, _) => const HomePage()),
    GoRoute(
      path: '/editor',
      builder: (_, s) => EditorPage(args: s.extra! as EditorArgs),
    ),
    GoRoute(path: '/retouch', builder: (_, s) => RetouchPage(input: s.extra as String?)),
    GoRoute(path: '/history', builder: (_, _) => const HistoryPage()),
    GoRoute(
      path: '/history/entry',
      builder: (_, s) => HistoryEntryPage(id: s.extra! as String),
    ),
    GoRoute(path: '/presets', builder: (_, _) => const PresetsPage()),
    GoRoute(path: '/queue', builder: (_, _) => const QueuePage()),
    GoRoute(path: '/storage', builder: (_, _) => const StoragePage()),
    GoRoute(path: '/models', builder: (_, _) => const ModelsPage()),
    GoRoute(path: '/settings', builder: (_, _) => const SettingsPage()),
    GoRoute(path: '/settings/advanced', builder: (_, _) => const AdvancedSettingsPage()),
    GoRoute(path: '/about', builder: (_, _) => const AboutPage()),
    GoRoute(path: '/onboarding', builder: (_, _) => const OnboardingPage()),
    GoRoute(path: '/report', builder: (_, _) => const ReportPage()),
  ],
);

class RefocalApp extends ConsumerWidget {
  const RefocalApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final code = settings.value?.languageCode;
    // First run: the introduction once settings are read (FR-ONB-001).
    ref.listen(settingsProvider, (prev, next) {
      final s = next.value;
      if (prev?.value == null && s != null && !s.onboardingDone) {
        unawaited(_router.push('/onboarding'));
      }
    });
    return MaterialApp.router(
      onGenerateTitle: (context) => AppLocalizations.of(context).appTitle,
      theme: ThemeData(
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFFFFFFF),
          brightness: Brightness.dark,
          surface: const Color(0xFF101010),
          onSurface: const Color(0xFFFFFFFF),
          primary: const Color(0xFFFFFFFF),
          onPrimary: const Color(0xFF101010),
        ),
        scaffoldBackgroundColor: const Color(0xFF000000),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.black,
          foregroundColor: Color(0xFFFFFFFF),
          surfaceTintColor: Colors.transparent,
        ),
        fontFamily: 'sans-serif',
        sliderTheme: const SliderThemeData(activeTrackColor: Colors.white, thumbColor: Colors.white, inactiveTrackColor: Color(0xFF404040)),
        dividerColor: const Color(0xFF292929),
        filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(
          minimumSize: const Size(0, 52),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        )),
        outlinedButtonTheme: OutlinedButtonThemeData(style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 50),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        )),
        bottomSheetTheme: const BottomSheetThemeData(
          backgroundColor: Color(0xFF101010), modalBackgroundColor: Color(0xFF101010),
          showDragHandle: true, surfaceTintColor: Colors.transparent,
        ),
        dialogTheme: const DialogThemeData(
          backgroundColor: Color(0xFF202020), surfaceTintColor: Colors.transparent,
        ),
      ),
      themeMode: ThemeMode.dark,
      locale: code == null ? null : Locale(code),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      routerConfig: _router,
      builder: (_, child) => DownloadBanner(router: _router, child: child!),
    );
  }
}
