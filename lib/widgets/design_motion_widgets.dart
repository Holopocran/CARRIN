import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Constantes globais de movimento e resposta do CARRIN.
/// Todas as interações respeitam o limite de 400 ms (Limiar de Doherty)
/// para manter sensação de resposta imediata.
class DesignMotion {
  DesignMotion._();

  static const Duration micro = Duration(milliseconds: 110);
  static const Duration fast = Duration(milliseconds: 180);
  static const Duration standard = Duration(milliseconds: 240);
  static const Duration spring = Duration(milliseconds: 320);
  static const Duration maxThreshold = Duration(milliseconds: 360);

  /// Scrim escuro consistente para foco em modais e bottom sheets.
  static const Color dimmedBarrierColor = Color(0x94000000);
}

/// 1) PULSAR PRA CONFIRMAR
/// Aplica um pulso elástico breve (`<= 280ms`) + resposta tátil opcional
/// sempre que [trigger] muda de valor (ex: marcar item, confirmar preço, selecionar aba).
class PulseConfirmWidget extends StatefulWidget {
  final Object? trigger;
  final Widget child;
  final double maxScale;
  final Duration duration;
  final bool enabled;
  final bool haptic;

  const PulseConfirmWidget({
    super.key,
    required this.trigger,
    required this.child,
    this.maxScale = 1.18,
    this.duration = const Duration(milliseconds: 260),
    this.enabled = true,
    this.haptic = false,
  });

  @override
  State<PulseConfirmWidget> createState() => _PulseConfirmWidgetState();
}

class _PulseConfirmWidgetState extends State<PulseConfirmWidget>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late Animation<double> _scale;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: widget.duration);
    _scale = _buildScaleAnimation(widget.maxScale);
  }

  Animation<double> _buildScaleAnimation(double peak) {
    return TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween<double>(begin: 1.0, end: peak)
            .chain(CurveTween(curve: Curves.easeOutCubic)),
        weight: 42,
      ),
      TweenSequenceItem(
        tween: Tween<double>(begin: peak, end: 1.0)
            .chain(CurveTween(curve: Curves.easeOutBack)),
        weight: 58,
      ),
    ]).animate(_controller);
  }

  @override
  void didUpdateWidget(covariant PulseConfirmWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.maxScale != widget.maxScale) {
      _scale = _buildScaleAnimation(widget.maxScale);
    }
    if (widget.enabled && oldWidget.trigger != widget.trigger) {
      if (widget.haptic) {
        HapticFeedback.selectionClick();
      }
      _controller.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    return ScaleTransition(
      scale: _scale,
      child: widget.child,
    );
  }
}

/// 3) ÍCONE COM DESFOQUE
/// Cápsula translúcida com `BackdropFilter` (glassmorphism sutil), borda especular
/// e cor adaptada ao tema claro/escuro.
class FrostedIconBadge extends StatelessWidget {
  final IconData? icon;
  final Widget? child;
  final Color color;
  final double size;
  final double iconSize;
  final double borderRadius;
  final double blurSigma;
  final EdgeInsetsGeometry? padding;

  const FrostedIconBadge({
    super.key,
    this.icon,
    this.child,
    required this.color,
    this.size = 40,
    this.iconSize = 20,
    this.borderRadius = 14,
    this.blurSigma = 8,
    this.padding,
  }) : assert(icon != null || child != null);

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final fillAlpha = isDark ? 0.22 : 0.14;
    final borderAlpha = isDark ? 0.32 : 0.24;

    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
        child: Container(
          width: padding == null ? size : null,
          height: padding == null ? size : null,
          padding: padding,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: color.withValues(alpha: fillAlpha),
            borderRadius: BorderRadius.circular(borderRadius),
            border: Border.all(
              color: color.withValues(alpha: borderAlpha),
              width: 1,
            ),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Colors.white.withValues(alpha: isDark ? 0.12 : 0.35),
                color.withValues(alpha: fillAlpha),
              ],
            ),
          ),
          child: child ?? Icon(icon, color: color, size: iconSize),
        ),
      ),
    );
  }
}

/// 4) EFEITO ELÁSTICO
/// Resposta elástica ao toque (compressão sutil ao pressionar + retorno com mola ao soltar),
/// sem interceptar gestos de scroll ou `InkWell` filhos.
class ElasticPress extends StatefulWidget {
  final Widget child;
  final double pressedScale;
  final bool enabled;

  const ElasticPress({
    super.key,
    required this.child,
    this.pressedScale = 0.96,
    this.enabled = true,
  });

  @override
  State<ElasticPress> createState() => _ElasticPressState();
}

class _ElasticPressState extends State<ElasticPress> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (!widget.enabled || _pressed == value) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _setPressed(true),
      onPointerUp: (_) => _setPressed(false),
      onPointerCancel: (_) => _setPressed(false),
      child: AnimatedScale(
        scale: _pressed ? widget.pressedScale : 1.0,
        duration: _pressed ? DesignMotion.micro : DesignMotion.spring,
        curve: _pressed ? Curves.easeOutQuad : Curves.elasticOut,
        child: widget.child,
      ),
    );
  }
}

/// 5) REVELAR COM MÁSCARA
/// Expande e revela conteúdo com recorte de máscara (`ClipRect`) + opacidade +
/// leve deslizamento vertical em menos de 400 ms.
class MaskedReveal extends StatelessWidget {
  final bool visible;
  final Widget child;
  final Duration duration;

  const MaskedReveal({
    super.key,
    required this.visible,
    required this.child,
    this.duration = DesignMotion.standard,
  });

  @override
  Widget build(BuildContext context) {
    return ClipRect(
      child: AnimatedSize(
        duration: duration,
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: visible
            ? TweenAnimationBuilder<double>(
                key: const ValueKey('masked_reveal_open'),
                tween: Tween<double>(begin: 0.0, end: 1.0),
                duration: duration,
                curve: Curves.easeOutCubic,
                builder: (context, value, child) {
                  return ClipRect(
                    child: Align(
                      alignment: Alignment.topCenter,
                      heightFactor: value.clamp(0.0, 1.0),
                      child: Opacity(
                        opacity: value.clamp(0.0, 1.0),
                        child: Transform.translate(
                          offset: Offset(0, (1.0 - value) * -8.0),
                          child: child,
                        ),
                      ),
                    ),
                  );
                },
                child: child,
              )
            : const SizedBox.shrink(),
      ),
    );
  }
}

/// 5) MÁSCARA DE BORDA EM LISTAS HORIZONTAIS
/// Aplica um fade suave na borda direita de trilhos horizontais de chips
/// para indicar visualmente que há mais conteúdo rolável.
class MaskedEdgeScroll extends StatelessWidget {
  final Widget child;
  final double fadeFraction;

  const MaskedEdgeScroll({
    super.key,
    required this.child,
    this.fadeFraction = 0.08,
  });

  @override
  Widget build(BuildContext context) {
    final startFade = (1.0 - fadeFraction).clamp(0.75, 0.98);
    return ShaderMask(
      shaderCallback: (Rect bounds) {
        return LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: const [Colors.white, Colors.white, Colors.transparent],
          stops: [0.0, startFade, 1.0],
        ).createShader(bounds);
      },
      blendMode: BlendMode.dstIn,
      child: child,
    );
  }
}

/// 6) ESCURECER O FUNDO (+ 10: LIMITE DE 400 MS)
/// Exibe diálogos com scrim escurecido + desfoque suave animado no fundo,
/// entrada elástica limpa (`240ms`) e foco absoluto no modal em primeiro plano.
Future<T?> showDimmedModalDialog<T>(
  BuildContext context,
  Widget dialog, {
  bool barrierDismissible = true,
  double blurSigma = 4.5,
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: DesignMotion.dimmedBarrierColor,
    transitionDuration: DesignMotion.standard,
    pageBuilder: (context, anim1, anim2) => dialog,
    transitionBuilder: (context, anim1, anim2, child) {
      final curved = CurvedAnimation(
        parent: anim1,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      final sigma = blurSigma * curved.value;
      return BackdropFilter(
        filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
        child: FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.93, end: 1.0).animate(curved),
            child: child,
          ),
        ),
      );
    },
  );
}

/// 6) ESCURECER O FUNDO PARA BOTTOM SHEETS
/// Abre bottom sheets com scrim mais escuro e desfoque suave de fundo.
Future<T?> showDimmedBottomSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = true,
  bool isDismissible = true,
}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: isScrollControlled,
    isDismissible: isDismissible,
    backgroundColor: Colors.transparent,
    barrierColor: DesignMotion.dimmedBarrierColor,
    builder: (ctx) => BackdropFilter(
      filter: ImageFilter.blur(sigmaX: 3.5, sigmaY: 3.5),
      child: builder(ctx),
    ),
  );
}
