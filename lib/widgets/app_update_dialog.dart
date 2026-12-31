import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../services/app_update_service.dart';
import '../services/notification_service.dart';
import '../screens/main_screen.dart';
import '../theme/app_themes.dart';

/// Modal compacto e amigável de instalação para o usuário final
class AppUpdateDialog extends StatefulWidget {
  final AppUpdateInfo updateInfo;
  final String? readyApkPath;
  final bool autoStartDownload;

  const AppUpdateDialog({
    super.key,
    required this.updateInfo,
    this.readyApkPath,
    this.autoStartDownload = false,
  });

  static bool isShowing = false;

  static Future<void> show(
    BuildContext context,
    AppUpdateInfo info, {
    String? readyApkPath,
    bool autoStartDownload = false,
  }) async {
    if (isShowing) return;
    isShowing = true;
    try {
      await showGeneralDialog(
        context: context,
        barrierDismissible: false, // Não fecha sozinho ao tocar fora acidentalmente
        barrierLabel: 'Fechar atualização',
        transitionDuration: const Duration(milliseconds: 300),
        pageBuilder: (context, anim1, anim2) => AppUpdateDialog(
          updateInfo: info,
          readyApkPath: readyApkPath,
          autoStartDownload: autoStartDownload,
        ),
        transitionBuilder: (context, anim1, anim2, child) {
          final curve = Curves.easeOutBack.transform(anim1.value);
          return Transform.scale(
            scale: curve,
            child: Opacity(
              opacity: anim1.value,
              child: child,
            ),
          );
        },
      );
    } finally {
      isShowing = false;
    }
  }

  /// Atalho para exibir o diálogo com o arquivo APK já baixado e pronto
  static Future<void> showReady(BuildContext context, AppUpdateInfo info, String filePath) {
    return show(context, info, readyApkPath: filePath);
  }

  /// Abre a tela de atualização diretamente ao tocar na notificação, preservando as notas da versão.
  static Future<void> openFromNotification({
    bool autoStartDownload = true,
    String? targetVersion,
    int? targetBuildNumber,
    List<String>? fallbackNotes,
  }) async {
    if (isShowing) return;

    // Aguarda o MainScreen estar totalmente montado para não ser fechado pela transição do SplashScreen
    for (int i = 0; i < 30; i++) {
      if (MainScreen.isReady && appNavigatorKey.currentContext != null) {
        break;
      }
      await Future.delayed(const Duration(milliseconds: 150));
    }

    // Intervalo de segurança para estabilização de rota pós-Splash
    await Future.delayed(const Duration(milliseconds: 350));

    BuildContext? ctx = appNavigatorKey.currentContext;
    if (ctx == null) return;

    AppUpdateInfo? info = await AppUpdateService.instance.checkForUpdate(ignoreDismissed: true);
    info ??= await AppUpdateService.instance.fetchLatestUpdateInfo();

    final cleanFallbackNotes = (fallbackNotes ?? const <String>[])
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    if (info != null && info.releaseNotes.isEmpty && cleanFallbackNotes.isNotEmpty) {
      info = AppUpdateInfo(
        version: info.version,
        buildNumber: info.buildNumber,
        releaseDate: info.releaseDate,
        title: info.title,
        releaseNotes: cleanFallbackNotes,
        apkUrl: info.apkUrl,
        sizeBytes: info.sizeBytes,
        isActive: info.isActive,
        forceUpdate: info.forceUpdate,
      );
    }

    // Fallback caso o servidor demore a responder no momento do clique
    if (info == null && targetVersion != null && targetVersion.isNotEmpty) {
      final cleanV = targetVersion.replaceFirst('v', '').trim();
      final bNum = targetBuildNumber ?? int.tryParse(cleanV.replaceAll('.', '')) ?? (AppUpdateService.currentBuildNumber + 1);
      info = AppUpdateInfo(
        version: cleanV,
        buildNumber: bNum,
        releaseDate: DateTime.now().toIso8601String(),
        title: 'CARRIN v$cleanV',
        releaseNotes: cleanFallbackNotes.isNotEmpty
            ? cleanFallbackNotes
            : ['Atualização com melhorias de estabilidade e novas funções.'],
        apkUrl: 'https://github.com/Holopocran/CARRIN/releases/download/v$cleanV/carrin_v$cleanV.apk',
      );
    }

    if (info != null && ctx.mounted) {
      final cached = await AppUpdateService.instance.getDownloadedApk(info);
      if (cached != null && ctx.mounted) {
        AppUpdateDialog.showReady(ctx, info, cached.path);
      } else if (ctx.mounted) {
        AppUpdateDialog.show(ctx, info, autoStartDownload: autoStartDownload);
      }
    }
  }

  @override
  State<AppUpdateDialog> createState() => _AppUpdateDialogState();
}

class _AppUpdateDialogState extends State<AppUpdateDialog> with WidgetsBindingObserver {
  bool _isDownloading = false;
  double _progress = 0.0;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  String? _errorMessage;
  bool _needsInstallPermission = false;
  bool _awaitingInstallPermissionReturn = false;
  String? _downloadedFilePath;
  bool _isNotesExpanded = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _downloadedFilePath = widget.readyApkPath;
    if (_downloadedFilePath == null) {
      AppUpdateService.instance.getDownloadedApk(widget.updateInfo).then((file) {
        if (file != null && mounted) {
          setState(() {
            _downloadedFilePath = file.path;
          });
        } else if (widget.autoStartDownload && mounted) {
          _startDownloadAndInstall();
        }
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _awaitingInstallPermissionReturn) {
      _awaitingInstallPermissionReturn = false;
      AppUpdateService.instance.canRequestPackageInstalls().then((canInstall) {
        if (!mounted) return;
        if (canInstall) {
          setState(() {
            _needsInstallPermission = false;
            _errorMessage = null;
          });
          if (_downloadedFilePath != null) {
            _triggerInstall(_downloadedFilePath!);
          }
        }
      });
    }
  }

  Future<void> _checkPermissionAndInstall(String filePath) async {
    final canInstall = await AppUpdateService.instance.canRequestPackageInstalls();
    if (!canInstall) {
      if (mounted) {
        setState(() {
          _needsInstallPermission = true;
        });
      }
      return;
    }
    await _triggerInstall(filePath);
  }

  Future<void> _startDownloadAndInstall() async {
    final partialBytes = await AppUpdateService.instance.getPartialApkBytes(widget.updateInfo);
    final knownTotal = widget.updateInfo.sizeBytes ?? 0;
    if (!mounted) return;
    setState(() {
      _isDownloading = true;
      _errorMessage = null;
      _receivedBytes = partialBytes;
      _totalBytes = knownTotal;
      _progress = (knownTotal > 0 && partialBytes > 0)
          ? (partialBytes / knownTotal).clamp(0.0, 1.0)
          : 0.0;
    });

    try {
      final file = await AppUpdateService.instance.downloadApk(
        apkUrl: widget.updateInfo.apkUrl,
        buildNumber: widget.updateInfo.buildNumber,
        version: widget.updateInfo.version,
        expectedSizeBytes: widget.updateInfo.sizeBytes,
        onProgress: (progress, received, total) {
          if (mounted) {
            setState(() {
              _progress = progress;
              _receivedBytes = received;
              _totalBytes = total;
            });
          }
        },
      );

      _downloadedFilePath = file.path;

      if (!mounted) {
        NotificationService().showUpdateReady(
          version: widget.updateInfo.version,
          apkPath: file.path,
        );
        return;
      }

      final canInstall = await AppUpdateService.instance.canRequestPackageInstalls();
      if (!canInstall) {
        if (mounted) {
          setState(() {
            _needsInstallPermission = true;
            _isDownloading = false;
          });
        }
        return;
      }

      await _triggerInstall(file.path);
    } catch (e) {
      final savedBytes = await AppUpdateService.instance.getPartialApkBytes(widget.updateInfo);
      if (mounted) {
        final rawErr = e.toString().replaceAll('Exception: ', '');
        setState(() {
          _isDownloading = false;
          _errorMessage = savedBytes > 0
              ? '$rawErr\n(${_formatMb(savedBytes)} salvos; toque em Instalar Atualização para continuar de onde parou.)'
              : rawErr;
        });
      }
    }
  }

  Future<void> _triggerInstall(String filePath) async {
    final success = await AppUpdateService.instance.installApk(filePath);
    if (success && mounted) {
      Navigator.pop(context);
    } else if (!success && mounted) {
      final canInstall = await AppUpdateService.instance.canRequestPackageInstalls();
      if (!canInstall && mounted) {
        setState(() {
          _isDownloading = false;
          _needsInstallPermission = true;
        });
        return;
      }
      final file = File(filePath);
      final stillValid = await AppUpdateService.isApkFileValid(
        file,
        expectedBytes: widget.updateInfo.sizeBytes,
      );
      if (!stillValid) {
        await AppUpdateService.instance.cleanOldDownloadedApks();
        if (mounted) {
          setState(() {
            _isDownloading = false;
            _downloadedFilePath = null;
            _errorMessage = 'O arquivo baixado estava incompleto e foi limpo do cache; toque para baixar novamente.';
          });
        }
      } else if (mounted) {
        setState(() {
          _isDownloading = false;
          _errorMessage = 'Não foi possível abrir o instalador do Android. Verifique a permissão e toque em Instalar Agora.';
        });
      }
    }
  }

  String _formatMb(int bytes) {
    final mb = bytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final colorScheme = theme.colorScheme;
    final info = widget.updateInfo;
    final isReady = _downloadedFilePath != null && !_isDownloading;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 390),
        child: Dialog(
          backgroundColor: isDark ? const Color(0xFF1A2234) : Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(28),
            side: BorderSide(
              color: const Color(0xFF10B981).withValues(alpha: 0.25),
              width: 1.2,
            ),
          ),
          insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Cabeçalho CARRIN
                Row(
                  children: [
                    Container(
                      width: 46,
                      height: 46,
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: const Color(0xFF10B981).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: const Color(0xFF10B981).withValues(alpha: 0.3),
                          width: 1,
                        ),
                      ),
                      child: Builder(
                        builder: (ctx) {
                          String activeIcon = 'assets/images/app_logo_transparent.png';
                          try {
                            activeIcon = Provider.of<ThemeProvider>(ctx, listen: false).appIcon;
                          } catch (_) {}
                          return Image.asset(
                            activeIcon,
                            fit: BoxFit.contain,
                            errorBuilder: (_, __, ___) => const Icon(
                              Icons.shopping_cart_rounded,
                              color: Color(0xFF10B981),
                              size: 24,
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            isReady ? 'Atualização Pronta!' : 'Nova Versão do CARRIN',
                            style: const TextStyle(
                              fontSize: 16.5,
                              fontWeight: FontWeight.bold,
                              letterSpacing: -0.2,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: Colors.grey.withValues(alpha: 0.15),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  'v${AppUpdateService.currentAppVersion}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: isDark ? Colors.white60 : Colors.black54,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              const Padding(
                                padding: EdgeInsets.symmetric(horizontal: 5),
                                child: Icon(Icons.arrow_forward_rounded, size: 12, color: Color(0xFF10B981)),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF10B981).withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  'v${info.version}',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFF10B981),
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),

                // Mensagem concisa
                Text(
                  isReady
                      ? 'O instalador foi baixado em segundo plano e está pronto para instalação.'
                      : (_isDownloading
                          ? 'Baixando atualização do aplicativo...'
                          : 'Uma versão mais recente está disponível com melhorias e correções.'),
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.45,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                ),
                const SizedBox(height: 12),

                // Link Expansível: Notas da versão (recolhido por padrão)
                Align(
                  alignment: Alignment.centerLeft,
                  child: InkWell(
                    onTap: () {
                      setState(() {
                        _isNotesExpanded = !_isNotesExpanded;
                      });
                    },
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              _isNotesExpanded ? 'Ocultar notas da versão' : 'Notas da versão',
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: colorScheme.primary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          Icon(
                            _isNotesExpanded ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                            size: 18,
                            color: colorScheme.primary,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // Conteúdo das Notas quando expandido
                if (_isNotesExpanded) ...[
                  const SizedBox(height: 8),
                  Container(
                    constraints: const BoxConstraints(maxHeight: 160),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: isDark ? Colors.white.withValues(alpha: 0.05) : Colors.grey.shade100,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: theme.dividerColor.withValues(alpha: 0.1)),
                    ),
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (info.releaseNotes.isEmpty)
                            const Text('• Melhorias de desempenho e correções gerais.', style: TextStyle(fontSize: 12))
                          else
                            ...info.releaseNotes.map(
                              (note) => Padding(
                                padding: const EdgeInsets.only(bottom: 5),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('• ', style: TextStyle(color: colorScheme.primary, fontWeight: FontWeight.bold, fontSize: 12)),
                                    Expanded(
                                      child: Text(
                                        note,
                                        style: const TextStyle(fontSize: 12, height: 1.3),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],

                // Barra de progresso caso esteja baixando
                if (_isDownloading) ...[
                  const SizedBox(height: 16),
                  LinearProgressIndicator(
                    value: _totalBytes > 0 ? _progress : null,
                    borderRadius: BorderRadius.circular(8),
                    minHeight: 6,
                    backgroundColor: const Color(0xFF10B981).withValues(alpha: 0.15),
                    color: const Color(0xFF10B981),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        _totalBytes > 0 ? '${(_progress * 100).toInt()}%' : 'Baixando...',
                        style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: Color(0xFF10B981)),
                      ),
                      if (_totalBytes > 0)
                        Text(
                          '${_formatMb(_receivedBytes)} / ${_formatMb(_totalBytes)}',
                          style: TextStyle(fontSize: 11.5, color: theme.hintColor),
                        ),
                    ],
                  ),
                ],

                // Aviso de Permissão Android
                if (_needsInstallPermission) ...[
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.amber.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.amber.withValues(alpha: 0.4)),
                    ),
                    child: Column(
                      children: [
                        const Text(
                          'O Android precisa da sua autorização para instalar atualizações por este aplicativo.',
                          style: TextStyle(fontSize: 12),
                        ),
                        const SizedBox(height: 8),
                        ElevatedButton.icon(
                          onPressed: () async {
                            _awaitingInstallPermissionReturn = true;
                            await AppUpdateService.instance.openInstallPermissionSettings();
                          },
                          icon: const Icon(Icons.security, size: 15),
                          label: const Text('Autorizar no Android', style: TextStyle(fontSize: 12)),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.amber.shade800,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],

                // Mensagem de Erro
                if (_errorMessage != null) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.red.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      _errorMessage!,
                      style: const TextStyle(color: Colors.redAccent, fontSize: 12),
                    ),
                  ),
                ],

                const SizedBox(height: 20),

                // Botões de Ação
                if (_isDownloading)
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: () {
                        Navigator.pop(context);
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: const Row(
                              children: [
                                SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                ),
                                SizedBox(width: 12),
                                Expanded(
                                  child: Text('Download continuando em segundo plano. Você será avisado para instalar!'),
                                ),
                              ],
                            ),
                            duration: const Duration(seconds: 4),
                            behavior: SnackBarBehavior.floating,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          ),
                        );
                      },
                      icon: const Icon(Icons.arrow_downward_rounded, size: 18),
                      label: const Text('Baixar em Segundo Plano'),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                      ),
                    ),
                  )
                else
                  Row(
                    children: [
                      if (!info.forceUpdate)
                        Expanded(
                          child: OutlinedButton(
                            onPressed: () {
                              AppUpdateService.instance.dismissBuild(info.buildNumber, version: info.version);
                              Navigator.pop(context);
                            },
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(vertical: 13),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                              side: BorderSide(color: isDark ? Colors.white24 : Colors.black12),
                            ),
                            child: const Text('Lembrar depois'),
                          ),
                        ),
                      if (!info.forceUpdate) const SizedBox(width: 10),
                      Expanded(
                        flex: info.forceUpdate ? 1 : 2,
                        child: ElevatedButton.icon(
                          onPressed: () {
                            if (isReady) {
                              _checkPermissionAndInstall(_downloadedFilePath!);
                            } else {
                              _startDownloadAndInstall();
                            }
                          },
                          icon: Icon(isReady ? Icons.install_mobile_rounded : Icons.download_rounded, size: 18),
                          label: Text(
                            isReady ? 'Instalar Agora' : 'Instalar Atualização',
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF10B981),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 13),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                            elevation: 0,
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
          ),
        ),
      ),
    );
  }
}
