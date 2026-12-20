import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'dashboard_screen.dart';
import 'month_selection_screen.dart';
import 'statistics_screen.dart';
import 'settings_screen.dart';
import '../providers/item_provider.dart';
import '../widgets/interactive_tab_tutorial.dart';
import '../services/app_update_service.dart';
import '../services/notification_service.dart';
import '../widgets/app_update_dialog.dart';
import '../widgets/design_motion_widgets.dart';

class MainScreen extends StatefulWidget {
  static final ValueNotifier<int> activeTabNotifier = ValueNotifier<int>(0);
  static bool isReady = false;
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => MainScreenState();
}

class MainScreenState extends State<MainScreen> with WidgetsBindingObserver {
  int _currentIndex = 0;
  late PageController _pageController;
  Timer? _tutorialSettleTimer;
  Timer? _updateCheckTimer;
  int? _programmaticTargetIndex;

  TutorialSection _sectionForTab(int index) {
    switch (index) {
      case 0:
        return TutorialSection.dashboard;
      case 1:
        return TutorialSection.carts;
      case 2:
        return TutorialSection.statistics;
      case 3:
      default:
        return TutorialSection.settings;
    }
  }

  void _scheduleTabTutorial(int index, {Duration delay = const Duration(milliseconds: 240)}) {
    // Mantém o tutorial automático apenas no Início (0) e nas Configurações (3)
    if (index != 0 && index != 3) return;
    _tutorialSettleTimer?.cancel();
    _tutorialSettleTimer = Timer(delay, () {
      if (!mounted || _currentIndex != index) return;
      if (_programmaticTargetIndex != null && _programmaticTargetIndex != index) return;
      final itemProvider = Provider.of<ItemProvider>(context, listen: false);
      InteractiveTabTutorial.checkAndShowIfFirstTime(
        context,
        _sectionForTab(index),
        userEmail: itemProvider.activeUserEmail,
      );
    });
  }

  @override
  void initState() {
    super.initState();
    MainScreen.isReady = true;
    WidgetsBinding.instance.addObserver(this);
    _pageController = PageController(initialPage: _currentIndex);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final itemProvider = Provider.of<ItemProvider>(context, listen: false);
      // Detecção silenciosa e invisível em segundo plano logo na inicialização
      itemProvider.detectNearbySupermarket(
        notify: false,
      );
      _scheduleTabTutorial(_currentIndex, delay: const Duration(milliseconds: 220));

      // Checagem automática de nova versão na abertura do app (cancelável no dispose)
      _updateCheckTimer?.cancel();
      _updateCheckTimer = Timer(const Duration(milliseconds: 2000), () async {
        if (!mounted) return;
        await NotificationService().checkAndSyncDismissedNotifications();
        AppUpdateService.instance.checkForUpdate().then((info) async {
          if (info != null && mounted && !AppUpdateDialog.isShowing) {
            final cached = await AppUpdateService.instance.getDownloadedApk(info);
            if (mounted && !AppUpdateDialog.isShowing) {
              AppUpdateDialog.show(context, info, readyApkPath: cached?.path);
            }
          }
        });
      });
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Reavalia o GPS silenciosamente sempre que o usuário reabrir o app
      Provider.of<ItemProvider>(context, listen: false).detectNearbySupermarket(
        notify: false,
      );
      // Sincroniza se o usuário jogou alguma notificação pro lado na barra do sistema
      NotificationService().checkAndSyncDismissedNotifications();
    }
  }

  @override
  void dispose() {
    MainScreen.isReady = false;
    _tutorialSettleTimer?.cancel();
    _updateCheckTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _pageController.dispose();
    super.dispose();
  }

  void switchTab(int index) {
    if (mounted) {
      _onItemTapped(index);
    }
  }

  void _onPageChanged(int index) {
    MainScreen.activeTabNotifier.value = index;
    final itemProvider = Provider.of<ItemProvider>(context, listen: false);
    itemProvider.setInteractingWithChart(false);
    setState(() {
      _currentIndex = index;
    });
    if (_programmaticTargetIndex != null && _programmaticTargetIndex != index) {
      return;
    }
    _scheduleTabTutorial(index, delay: const Duration(milliseconds: 240));
  }

  Future<void> _onItemTapped(int index) async {
    if (index == _currentIndex) return;
    _tutorialSettleTimer?.cancel();
    _programmaticTargetIndex = index;
    await _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
    if (!mounted) return;
    _programmaticTargetIndex = null;
    _scheduleTabTutorial(index, delay: const Duration(milliseconds: 80));
  }

  @override
  Widget build(BuildContext context) {
    final itemProvider = Provider.of<ItemProvider>(context);
    final isChartInteracting = itemProvider.isInteractingWithChart;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cardColor = Theme.of(context).cardColor;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        systemNavigationBarColor: cardColor,
        systemNavigationBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
        systemNavigationBarDividerColor: Colors.transparent,
      ),
      child: PopScope(
        canPop: _currentIndex == 0,
        onPopInvokedWithResult: (didPop, result) {
          if (didPop) {
            return;
          }
          _onItemTapped(0);
        },
        child: Scaffold(
          body: PageView(
            controller: _pageController,
            onPageChanged: _onPageChanged,
            physics: isChartInteracting
                ? const NeverScrollableScrollPhysics()
                : const BouncingScrollPhysics(),
            children: const [
              DashboardScreen(),
              MonthSelectionScreen(),
              StatisticsScreen(),
              SettingsScreen(),
            ],
          ),
          bottomNavigationBar: Container(
            decoration: BoxDecoration(
              color: cardColor,
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.05),
                  blurRadius: 10,
                  offset: const Offset(0, -2),
                ),
              ],
            ),
            child: SafeArea(
              top: false,
              left: false,
              right: false,
              bottom: true,
              child: BottomNavigationBar(
                currentIndex: _currentIndex,
                elevation: 0,
                onTap: _onItemTapped,
                type: BottomNavigationBarType.fixed,
                backgroundColor: cardColor,
                selectedItemColor: Theme.of(context).primaryColor,
                unselectedItemColor: isDark ? Colors.grey : Colors.grey.shade600,
                showSelectedLabels: true,
                showUnselectedLabels: true,
                selectedLabelStyle: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                unselectedLabelStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 11),
                items: [
                  BottomNavigationBarItem(
                    icon: const Icon(Icons.home_outlined),
                    activeIcon: _buildActiveNavIcon(Icons.home, 0),
                    label: 'Início',
                  ),
                  BottomNavigationBarItem(
                    icon: const Icon(Icons.shopping_cart_outlined),
                    activeIcon: _buildActiveNavIcon(Icons.shopping_cart, 1),
                    label: 'Carrinhos',
                  ),
                  BottomNavigationBarItem(
                    icon: const Icon(Icons.bar_chart_outlined),
                    activeIcon: _buildActiveNavIcon(Icons.bar_chart, 2),
                    label: 'Análises',
                  ),
                  BottomNavigationBarItem(
                    icon: const Icon(Icons.settings_outlined),
                    activeIcon: _buildActiveNavIcon(Icons.settings, 3),
                    label: 'Ajustes',
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildActiveNavIcon(IconData icon, int tabIndex) {
    return PulseConfirmWidget(
      trigger: _currentIndex == tabIndex,
      maxScale: 1.15,
      child: FrostedIconBadge(
        icon: icon,
        color: Theme.of(context).primaryColor,
        size: 36,
        iconSize: 20,
        borderRadius: 12,
        blurSigma: 6,
      ),
    );
  }
}
