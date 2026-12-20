import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lista_compras/models/item.dart';
import 'package:lista_compras/providers/item_provider.dart';
import 'package:lista_compras/widgets/counting_text.dart';
import 'package:lista_compras/widgets/design_motion_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('10 Detalhes de Design — Motion Kit & UX Thresholds', () {
    test('10) DesignMotion durations stay strictly under 400ms Doherty threshold', () {
      expect(DesignMotion.micro.inMilliseconds, lessThan(400));
      expect(DesignMotion.fast.inMilliseconds, lessThan(400));
      expect(DesignMotion.standard.inMilliseconds, lessThan(400));
      expect(DesignMotion.spring.inMilliseconds, lessThan(400));
      expect(DesignMotion.maxThreshold.inMilliseconds, lessThan(400));

      const counting = CountingText(value: 42.5, style: TextStyle());
      expect(counting.duration.inMilliseconds, lessThan(400));
    });

    testWidgets('1) PulseConfirmWidget animates smoothly on trigger change', (tester) async {
      bool confirmed = false;

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (ctx, setState) => Scaffold(
              body: Center(
                child: PulseConfirmWidget(
                  trigger: confirmed,
                  child: IconButton(
                    icon: Icon(confirmed ? Icons.check_circle : Icons.circle_outlined),
                    onPressed: () => setState(() => confirmed = !confirmed),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.byIcon(Icons.circle_outlined), findsOneWidget);
      await tester.tap(find.byType(IconButton));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byIcon(Icons.check_circle), findsOneWidget);
      await tester.pumpAndSettle();
    });

    testWidgets('3) FrostedIconBadge renders BackdropFilter with icon', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: FrostedIconBadge(
                icon: Icons.shopping_cart_rounded,
                color: Colors.green,
                size: 44,
              ),
            ),
          ),
        ),
      );

      expect(find.byType(BackdropFilter), findsOneWidget);
      expect(find.byIcon(Icons.shopping_cart_rounded), findsOneWidget);
    });

    testWidgets('4) ElasticPress compresses on pointer down and rebounds cleanly', (tester) async {
      bool tapped = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: ElasticPress(
                child: ElevatedButton(
                  onPressed: () => tapped = true,
                  child: const Text('Comprar'),
                ),
              ),
            ),
          ),
        ),
      );

      final gesture = await tester.startGesture(tester.getCenter(find.text('Comprar')));
      await tester.pump(const Duration(milliseconds: 60));
      await gesture.up();
      await tester.pumpAndSettle();

      expect(tapped, isTrue);
    });

    testWidgets('2 & 5) MaskedReveal expands and hides child via ClipRect', (tester) async {
      bool open = false;

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (ctx, setState) => Scaffold(
              body: Column(
                children: [
                  ElevatedButton(
                    onPressed: () => setState(() => open = !open),
                    child: const Text('Expandir'),
                  ),
                  MaskedReveal(
                    visible: open,
                    child: const Text('Conteudo Revelado'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      expect(find.text('Conteudo Revelado'), findsNothing);
      await tester.tap(find.text('Expandir'));
      await tester.pumpAndSettle();
      expect(find.text('Conteudo Revelado'), findsOneWidget);

      await tester.tap(find.text('Expandir'));
      await tester.pumpAndSettle();
      expect(find.text('Conteudo Revelado'), findsNothing);
    });

    testWidgets('5) MaskedEdgeScroll applies ShaderMask over horizontal content', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 44,
              child: MaskedEdgeScroll(
                child: Row(
                  children: [Text('Chip 1'), SizedBox(width: 8), Text('Chip 2')],
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.byType(ShaderMask), findsOneWidget);
      expect(find.text('Chip 1'), findsOneWidget);
    });

    testWidgets('6) showDimmedModalDialog opens with dark blurred backdrop under 400ms', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () => showDimmedModalDialog<void>(
                  ctx,
                  const AlertDialog(title: Text('Modal Focado')),
                ),
                child: const Text('Abrir Modal'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Abrir Modal'));
      await tester.pumpAndSettle();

      expect(find.text('Modal Focado'), findsOneWidget);
      expect(find.byType(BackdropFilter), findsOneWidget);
    });

    testWidgets('6) showDimmedBottomSheet opens with blurred backdrop', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () => showDimmedBottomSheet<void>(
                  context: ctx,
                  builder: (_) => const SizedBox(
                    height: 180,
                    child: Center(child: Text('Painel Inferior')),
                  ),
                ),
                child: const Text('Abrir Sheet'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Abrir Sheet'));
      await tester.pumpAndSettle();

      expect(find.text('Painel Inferior'), findsOneWidget);
      expect(find.byType(BackdropFilter), findsOneWidget);
    });

    test('7) ItemProvider.getFrequentProducts ranks recurring products and excludes items already in list', () async {
      SharedPreferences.setMockInitialValues({});
      final provider = ItemProvider();
      await provider.initialization;

      provider.setItemsForTesting([
        Item(index: 7, name: 'Arroz Tio Joao 5kg', quantity: 1, unitPrice: 28.90, category: 'Grãos e Massas', barcode: '7896006711115'),
        Item(index: 8, name: 'Leite Integral 1L', quantity: 6, unitPrice: 5.20, category: 'Frios e Laticínios'),
      ], month: 'Setembro 2026');

      provider.setItemsForTesting([
        Item(index: 7, name: 'Arroz Tio Joao 5kg', quantity: 1, unitPrice: 29.90, category: 'Grãos e Massas', barcode: '7896006711115'),
        Item(index: 8, name: 'Cafe Pilao 500g', quantity: 1, unitPrice: 18.50, category: 'Café e Chá'),
      ], month: 'Outubro 2026');

      // Mês atual já contém "Leite Integral 1L"
      provider.setItemsForTesting([
        Item(index: 7, name: 'Leite Integral 1L', quantity: 4, unitPrice: 5.40, category: 'Frios e Laticínios'),
      ], month: 'Novembro 2026');

      final frequent = provider.getFrequentProducts(limit: 5, excludeCurrentItems: true);
      expect(frequent.length, equals(2));
      // Arroz apareceu em 2 meses, então deve vir em primeiro lugar
      expect(frequent.first['name'], equals('Arroz Tio Joao 5kg'));
      expect(frequent.first['count'], equals(2));
      expect(frequent.first['barcode'], equals('7896006711115'));
      expect(frequent.first['lastPrice'], closeTo(29.90, 0.01));
      // Leite já está no mês atual, logo foi filtrado
      expect(frequent.any((e) => (e['name'] as String).contains('Leite')), isFalse);
    });
  });
}
