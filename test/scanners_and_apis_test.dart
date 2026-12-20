import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lista_compras/services/barcode_lookup_service.dart';
import 'package:lista_compras/services/receipt_parser.dart';
import 'package:lista_compras/services/sefaz_receipt_service.dart';

void main() {
  group('BarcodeLookupService — Scale Barcodes, Multi-API & UTF-8', () {
    setUp(() {
      BarcodeLookupService.instance.clearCache();
    });

    test('parseScaleBarcode extracts exact 5-digit price before check digit', () {
      // Padrão GS1 balança BR: 2 (prefixo) + 01234 (PLU) + 0 + 01590 (R$ 15,90) + 8 (check)
      final info = BarcodeLookupService.instance.parseScaleBarcode('2012340015908');
      expect(info, isNotNull);
      expect(info!.baseCode, equals('201234'));
      expect(info.price, closeTo(15.90, 0.001));

      // Outro caso: R$ 42,75 -> 2005550042751
      final info2 = BarcodeLookupService.instance.parseScaleBarcode('2005550042751');
      expect(info2, isNotNull);
      expect(info2!.price, closeTo(42.75, 0.001));

      // EAN normal não é balança
      expect(BarcodeLookupService.instance.parseScaleBarcode('7894900011517'), isNull);
    });

    test('lookup decodes UTF-8 accents from br.openfoodfacts.org accurately', () async {
      final mockClient = MockClient((request) async {
        if (request.url.host == 'br.openfoodfacts.org') {
          final body = utf8.encode(jsonEncode({
            'status': 1,
            'product': {
              'product_name_pt': 'Açaí com Guaraná',
              'brands': 'Frooty',
              'quantity': '500g',
            },
          }));
          return http.Response.bytes(body, 200, headers: {'content-type': 'application/json'});
        }
        return http.Response('{"status":0}', 404);
      });

      final product = await BarcodeLookupService.instance.lookup(
        '7898901234561',
        client: mockClient,
      );

      expect(product, isNotNull);
      expect(product!.name, contains('Açaí'));
      expect(product.name, contains('Guaraná'));
      expect(product.name, contains('500g'));
      expect(product.source, equals('online'));
      expect(BarcodeLookupService.instance.lastLookupStatus, equals(BarcodeLookupStatus.foundOnline));
    });

    test('lookup falls back to api.upcitemdb.com when OpenFacts hosts return 404', () async {
      final mockClient = MockClient((request) async {
        if (request.url.host == 'api.upcitemdb.com') {
          final body = utf8.encode(jsonEncode({
            'code': 'OK',
            'items': [
              {
                'title': 'Detergente Líquido Neutro',
                'brand': 'Ypê',
                'size': '500ml',
              },
            ],
          }));
          return http.Response.bytes(body, 200, headers: {'content-type': 'application/json'});
        }
        return http.Response('{"status":0}', 404);
      });

      final product = await BarcodeLookupService.instance.lookup(
        '7896098900253',
        client: mockClient,
      );

      expect(product, isNotNull);
      expect(product!.name, contains('Detergente'));
      expect(product.name, contains('Ypê'));
      expect(product.category, equals('Limpeza'));
      expect(BarcodeLookupService.instance.lastLookupStatus, equals(BarcodeLookupStatus.foundOnline));
    });

    test('lookup distinguishes networkError from notFound and avoids web calls for scale labels', () async {
      final offlineClient = MockClient((_) async => throw Exception('No route to host'));
      final offlineRes = await BarcodeLookupService.instance.lookup(
        '7891000100103',
        client: offlineClient,
      );
      expect(offlineRes, isNull);
      expect(BarcodeLookupService.instance.lastLookupStatus, equals(BarcodeLookupStatus.networkError));
      expect(BarcodeLookupService.instance.lastLookupMessage, contains('conexão'));

      final notFoundClient = MockClient((_) async => http.Response('{"status":0}', 404));
      final notFoundRes = await BarcodeLookupService.instance.lookup(
        '7891000100104',
        client: notFoundClient,
      );
      expect(notFoundRes, isNull);
      expect(BarcodeLookupService.instance.lastLookupStatus, equals(BarcodeLookupStatus.notFound));

      // Scale barcode must not fail on network — identifies scale status directly
      int networkHits = 0;
      final countingClient = MockClient((_) async {
        networkHits++;
        return http.Response('', 404);
      });
      final scaleRes = await BarcodeLookupService.instance.lookup(
        '2012340015908',
        client: countingClient,
      );
      expect(scaleRes, isNull);
      expect(networkHits, equals(0));
      expect(BarcodeLookupService.instance.lastLookupStatus, equals(BarcodeLookupStatus.foundScale));
      expect(BarcodeLookupService.instance.lastLookupMessage, contains('15,90'));
    });
  });

  group('SefazReceiptService — HTTPS Upgrade, Fallbacks & BrasilAPI CNPJ', () {
    test('upgrades http:// SEFAZ QR URL to https:// first and parses .txtTit2 (SEFAZ-RJ/SVRS)', () async {
      final visitedUrls = <String>[];
      const htmlRj = '''
<html><body>
  <div class="txtTopo">SUPERMERCADOS GUANABARA</div>
  <table id="tabResult">
    <tr id="Item + 1">
      <td>
        <span class="txtTit2">CAFE PILAO TRADICIONAL 500G</span>
        <span class="RCod">(Código: 7896089011357)</span>
        <span class="Rqtd">Qtde.: 2</span>
        <span class="RUN">UN: UN</span>
        <span class="RvlUnit">Vl. Unit.: 18,90</span>
      </td>
      <td><span class="valor">37,80</span></td>
    </tr>
  </table>
</body></html>
''';

      final mockClient = MockClient((request) async {
        visitedUrls.add(request.url.toString());
        return http.Response(htmlRj, 200, headers: {'content-type': 'text/html; charset=utf-8'});
      });

      final res = await SefazReceiptService.instance.fetchItemsFromQrUrl(
        'http://www4.fazenda.rj.gov.br/consultaNFCe/QRCode?p=33260512345678000195650010000123451000123456|2|1|1|ABC',
        client: mockClient,
      );

      expect(visitedUrls.first, startsWith('https://'));
      expect(res.uf, equals('RJ'));
      expect(res.storeName, contains('Guanabara'));
      expect(res.items.length, equals(1));
      expect(res.items.first.name, contains('Cafe pilao'));
      expect(res.items.first.quantity, equals(2.0));
      expect(res.items.first.unitPrice, closeTo(18.90, 0.01));
      expect(res.items.first.barcode, equals('7896089011357'));
    });

    test('falls back to http:// when https:// fails and parses generic #myTable + BrasilAPI CNPJ store name', () async {
      final visitedSchemes = <String>[];
      const htmlMg = '''
<html><body>
  <table id="myTable">
    <tr>
      <td>ARROZ CAMIL 5KG</td>
      <td>2 UN</td>
      <td>28,50</td>
    </tr>
    <tr>
      <td>FEIJAO PRETO 1KG</td>
      <td>1 UN</td>
      <td>7,90</td>
    </tr>
  </table>
</body></html>
''';

      final mockClient = MockClient((request) async {
        if (request.url.host == 'brasilapi.com.br') {
          final body = utf8.encode(jsonEncode({
            'nome_fantasia': 'SUPERMERCADOS BH',
            'razao_social': 'SUPERMERCADOS BH COMERCIO DE ALIMENTOS S/A',
          }));
          return http.Response.bytes(body, 200, headers: {'content-type': 'application/json'});
        }
        visitedSchemes.add(request.url.scheme);
        if (request.url.scheme == 'https') {
          throw Exception('TLS handshake failed');
        }
        return http.Response(htmlMg, 200, headers: {'content-type': 'text/html; charset=utf-8'});
      });

      final res = await SefazReceiptService.instance.fetchItemsFromQrUrl(
        'http://nfce.fazenda.mg.gov.br/portalnfce/sistema/qrcode.xhtml?p=31260512345678000195650010000123451000123456|2|1|1|XYZ',
        client: mockClient,
      );

      expect(visitedSchemes, equals(['https', 'http']));
      expect(res.storeName, equals('Supermercados BH'));
      expect(res.items.length, equals(2));
      expect(res.items[0].name, contains('Arroz camil'));
      expect(res.items[0].quantity, equals(2.0));
      expect(res.items[0].supermarket, equals('Supermercados BH'));
      expect(res.items[1].name, contains('Feijao preto'));
    });

    test('detects SEFAZ CAPTCHA/WAF protection honestly without bypassing', () {
      const wafHtml = '<html><body><div class="g-recaptcha">Validação de segurança</div></body></html>';
      expect(
        () => SefazReceiptService.instance.parseSefazHtml(htmlContent: wafHtml),
        throwsA(isA<SefazParseException>()),
      );

      final mockClient = MockClient((_) async => http.Response(wafHtml, 200));
      expect(
        () => SefazReceiptService.instance.fetchItemsFromQrUrl(
          'https://www4.fazenda.rj.gov.br/consultaNFCe/QRCode?p=33260512345678000195650010000123451000123456|2|1|1|ABC',
          client: mockClient,
        ),
        throwsA(isA<SefazCaptchaException>()),
      );
    });
  });

  group('ReceiptParser — Spatial Bounding-Box OCR & Keyword Accuracy', () {
    test('parseOcrLines reconstructs multi-column thermal receipt rows accurately', () {
      // Simula ML Kit retornando coluna esquerda (nomes) em blocos separados da coluna direita (preços)
      const ocrLines = [
        ReceiptOcrLine(text: 'SUPERMERCADO MODELO', left: 20, top: 10, right: 280, bottom: 35),
        ReceiptOcrLine(text: 'ARROZ TIO JOAO 5KG', left: 20, top: 80, right: 220, bottom: 102),
        ReceiptOcrLine(text: 'LEITE INTEGRAL 1L', left: 20, top: 120, right: 210, bottom: 142),
        ReceiptOcrLine(text: '29,90', left: 320, top: 82, right: 390, bottom: 103),
        ReceiptOcrLine(text: '2 UN X 4,99 9,98', left: 260, top: 121, right: 395, bottom: 143),
        ReceiptOcrLine(text: 'TOTAL R\$', left: 20, top: 180, right: 120, bottom: 202),
        ReceiptOcrLine(text: '39,88', left: 320, top: 181, right: 390, bottom: 202),
      ];

      final res = ReceiptParser.parseOcrLines(ocrLines);
      expect(res.storeName, contains('Supermercado Modelo'));
      expect(res.items.length, equals(2));
      expect(res.items[0].name, contains('Arroz tio joao 5kg'));
      expect(res.items[0].unitPrice, closeTo(29.90, 0.01));
      expect(res.items[1].name, contains('Leite integral 1l'));
      expect(res.items[1].quantity, equals(2.0));
      expect(res.items[1].unitPrice, closeTo(4.99, 0.01));
    });

    test('preserves products named Colgate Total 12 and Extrato de Tomate while still ignoring receipt totals', () {
      const receipt = '''
SUPERMERCADO TESTE
001 COLGATE TOTAL 12 90G 1 UN X 8,90 8,90
002 EXTRATO DE TOMATE ELEFANTE 340G 2 UN X 6,50 13,00
EXTRATO SAT 000999
TOTAL R\$ 21,90
''';

      final items = ReceiptParser.parse(receipt);
      expect(items.length, equals(2));
      expect(items[0].name.toLowerCase(), contains('colgate total 12'));
      expect(items[0].unitPrice, closeTo(8.90, 0.01));
      expect(items[1].name.toLowerCase(), contains('extrato de tomate'));
      expect(items[1].quantity, equals(2.0));
      expect(items[1].unitPrice, closeTo(6.50, 0.01));
    });
  });
}
