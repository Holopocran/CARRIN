import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import '../models/item.dart';
import '../providers/item_provider.dart';
import 'receipt_parser.dart';

/// Exceção lançada quando a SEFAZ exige CAPTCHA ou proteção anti-robô/WAF.
class SefazCaptchaException implements Exception {
  final String message;
  const SefazCaptchaException([this.message = 'A SEFAZ solicitou validação pelo navegador.']);

  @override
  String toString() => message;
}

/// Exceção lançada quando a página foi carregada, mas não foi possível extrair itens válidos.
class SefazParseException implements Exception {
  final String message;
  const SefazParseException(this.message);

  @override
  String toString() => message;
}

/// Serviço responsável por consultar diretamente a SEFAZ estadual a partir da URL do QR Code
/// e extrair todos os produtos comprados, quantidades, valores e dados do estabelecimento.
class SefazReceiptService {
  SefazReceiptService._();
  static final SefazReceiptService instance = SefazReceiptService._();

  /// Headers que emulam um navegador mobile real para evitar bloqueios triviais da SEFAZ
  static const Map<String, String> _browserHeaders = {
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.6367.82 Mobile Safari/537.36',
    'Accept':
        'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8',
    'Accept-Language': 'pt-BR,pt;q=0.9,en-US;q=0.8,en;q=0.7',
    'Cache-Control': 'no-cache',
    'Pragma': 'no-cache',
    'Upgrade-Insecure-Requests': '1',
  };

  /// Consulta a SEFAZ via HTTP e converte a resposta HTML em um [ReceiptParseResult] com todos os itens.
  /// Faz upgrade automático de URLs legadas `http://` para `https://` com fallback seguro para `http://`.
  Future<ReceiptParseResult> fetchItemsFromQrUrl(
    String qrUrl, {
    http.Client? client,
  }) async {
    final cleanUrl = qrUrl.trim();
    if (!cleanUrl.startsWith('http://') && !cleanUrl.startsWith('https://')) {
      throw const FormatException('URL do QR Code inválida.');
    }

    final initialParse = ReceiptParser.parseNfcUrl(cleanUrl);
    final nfcKey = initialParse.nfcKey;
    final uf = initialParse.uf;
    final cnpjFromKey = initialParse.cnpj;

    final List<String> candidateUrls = cleanUrl.startsWith('http://')
        ? [cleanUrl.replaceFirst('http://', 'https://'), cleanUrl]
        : [cleanUrl];

    final httpClient = client ?? http.Client();
    final bool ownsClient = client == null;
    http.Response? response;
    Object? lastError;

    try {
      for (final candidate in candidateUrls) {
        try {
          final uri = Uri.parse(candidate);
          final res = await httpClient
              .get(uri, headers: _browserHeaders)
              .timeout(const Duration(seconds: 15));
          response = res;
          if (res.statusCode == 200) {
            break;
          }
        } catch (e) {
          lastError = e;
          debugPrint('Aviso na conexão com SEFAZ ($candidate): $e');
        }
      }

      if (response == null) {
        throw Exception(
          'Não foi possível conectar ao portal da SEFAZ ($lastError). Verifique sua internet.',
        );
      }

      if (response.statusCode != 200) {
        throw Exception(
          'A SEFAZ retornou erro ${response.statusCode}. O portal pode estar indisponível no momento.',
        );
      }

      // Decodifica o HTML respeitando o encoding da SEFAZ (muitas usam ISO-8859-1 / Latin1)
      String htmlContent;
      final contentType = response.headers['content-type']?.toLowerCase() ?? '';
      if (contentType.contains('iso-8859-1') || contentType.contains('latin1')) {
        htmlContent = latin1.decode(response.bodyBytes);
      } else {
        try {
          htmlContent = utf8.decode(response.bodyBytes);
        } catch (_) {
          htmlContent = latin1.decode(response.bodyBytes);
        }
      }

      // Verifica se a SEFAZ apresentou um CAPTCHA ou desafio WAF F5 BIG-IP
      _checkForCaptcha(htmlContent);

      // Realiza o parse do documento HTML
      var parsed = parseSefazHtml(
        htmlContent: htmlContent,
        nfcKey: nfcKey,
        uf: uf,
        cnpjFallback: cnpjFromKey,
      );

      // Enriquecimento opcional do nome da loja via BrasilAPI quando o HTML não trouxe o cabeçalho
      if ((parsed.storeName == null || parsed.storeName!.trim().isEmpty) &&
          parsed.cnpj != null) {
        final resolvedStore = await lookupStoreNameByCnpj(
          parsed.cnpj!,
          client: httpClient,
        ).catchError((_) => null);
        if (resolvedStore != null && resolvedStore.isNotEmpty) {
          parsed = parsed.copyWith(
            storeName: resolvedStore,
            items: parsed.items
                .map((it) => it.copyWith(supermarket: resolvedStore))
                .toList(),
          );
        }
      }

      return parsed;
    } finally {
      if (ownsClient) {
        httpClient.close();
      }
    }
  }

  /// Consulta o nome fantasia / razão social de um estabelecimento pelo CNPJ na BrasilAPI (sem chave).
  Future<String?> lookupStoreNameByCnpj(
    String cnpj, {
    http.Client? client,
  }) async {
    final digits = cnpj.replaceAll(RegExp(r'\D'), '');
    if (digits.length != 14) return null;

    final httpClient = client ?? http.Client();
    final bool ownsClient = client == null;
    try {
      final uri = Uri.parse('https://brasilapi.com.br/api/cnpj/v1/$digits');
      final response = await httpClient.get(
        uri,
        headers: const {
          'User-Agent': 'CarrinApp/1.3 (Android; pt-BR; https://github.com/Holopocran/CARRIN)',
          'Accept': 'application/json',
        },
      ).timeout(const Duration(seconds: 5));

      if (response.statusCode != 200) return null;
      final decoded = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
      if (decoded is! Map<String, dynamic>) return null;

      final fantasia = (decoded['nome_fantasia'] as String?)?.trim() ?? '';
      final razao = (decoded['razao_social'] as String?)?.trim() ?? '';
      final chosen = fantasia.isNotEmpty ? fantasia : razao;
      if (chosen.isEmpty) return null;

      return chosen
          .replaceAll(RegExp(r'\s+'), ' ')
          .split(' ')
          .map((w) {
            if (w.isEmpty) return '';
            final lower = w.toLowerCase();
            if (w.length <= 2 && ['de', 'da', 'do', 'em', 'e'].contains(lower)) {
              return lower;
            }
            if (w.length <= 2) return w.toUpperCase();
            return w[0].toUpperCase() + w.substring(1).toLowerCase();
          })
          .join(' ');
    } catch (_) {
      return null;
    } finally {
      if (ownsClient) {
        httpClient.close();
      }
    }
  }

  /// Verifica indicadores comuns de CAPTCHA ou proteção de bot nos portais estaduais (F5 BIG-IP, reCAPTCHA, etc.)
  void _checkForCaptcha(String html) {
    final lower = html.toLowerCase();
    
    // Indicadores de WAF / Bot protection que requerem execução de JavaScript (ex: F5 BIG-IP da SEFAZ-RJ)
    final isBotProtection = lower.contains('/tspd/') ||
        lower.contains('loaderconfig') ||
        lower.contains('acesso bloqueado e/ou negado') ||
        lower.contains('acesso negado');

    final hasCaptchaKeywords = lower.contains('g-recaptcha') ||
        lower.contains('h-captcha') ||
        lower.contains('cf-turnstile') ||
        lower.contains('recaptcha') ||
        lower.contains('não sou um robô') ||
        lower.contains('nao sou um robo') ||
        lower.contains('digite os caracteres') ||
        lower.contains('validação de segurança') ||
        lower.contains('validacao de seguranca');

    // Se tiver indicador de captcha ou WAF e não tiver os elementos típicos de itens da NFC-e
    final hasItemsTable = lower.contains('txttit') ||
        lower.contains('txttit2') ||
        lower.contains('fixo-prod-desc') ||
        lower.contains('item +') ||
        lower.contains('rcod') ||
        lower.contains('rvlunit') ||
        lower.contains('id="mytable"') ||
        lower.contains("id='mytable'");

    if ((isBotProtection || hasCaptchaKeywords) && !hasItemsTable) {
      throw const SefazCaptchaException(
        'A SEFAZ deste estado utiliza proteção de segurança que requer validação pelo navegador.',
      );
    }
  }

  /// Extrai itens, estabelecimento e totais a partir do HTML puro retornado pela SEFAZ
  ReceiptParseResult parseSefazHtml({
    required String htmlContent,
    String? nfcKey,
    String? uf,
    String? cnpjFallback,
  }) {
    final document = html_parser.parse(htmlContent);

    // 1. Extração do Nome do Estabelecimento
    String? storeName = _extractStoreName(document);

    // 2. Extração do CNPJ
    String? cnpj = _extractCnpj(document) ?? cnpjFallback;

    // 3. Extração dos Itens
    final List<Item> items = [];

    // Padrão 1: ENCAT / SVRS (RJ, RS, PR, BA, DF, etc.) - Tabela com <tr id="Item + X">
    final itemRows = document.querySelectorAll('tr[id^="Item"], tr.linha-item, table#tabResult tr');

    for (final row in itemRows) {
      final item = _parseEncatRow(row, storeName);
      if (item != null) {
        items.add(item);
      }
    }

    // Padrão 2: Fallback para seletores específicos caso não use tr[id^="Item"] (inclui .txtTit2 da SEFAZ-RJ/SVRS)
    if (items.isEmpty) {
      final altTitles = document.querySelectorAll('.txtTit, .txtTit2, .fixo-prod-desc, .prod-desc');
      for (final titleEl in altTitles) {
        final parent = titleEl.parent?.parent ?? titleEl.parent;
        if (parent != null) {
          final item = _parseEncatRow(parent, storeName);
          if (item != null && !items.any((x) => x.name == item.name && x.unitPrice == item.unitPrice)) {
            items.add(item);
          }
        }
      }
    }

    // Padrão 3: Fallback tabular genérico (SEFAZ-MG #myTable, SEFAZ-SP, tabelas Bootstrap sem classes ENCAT)
    if (items.isEmpty) {
      final tableRows = document.querySelectorAll('#myTable tr, table.table tr, table tr');
      for (final row in tableRows) {
        final item = _parseGenericTableRow(row, storeName);
        if (item != null &&
            !items.any((x) => x.name == item.name && x.unitPrice == item.unitPrice && x.quantity == item.quantity)) {
          items.add(item);
        }
      }
    }

    // Padrão 4: Fallback de texto estruturado (quando o portal muda classes HTML mas mantém descrição e valores)
    if (items.isEmpty) {
      final plainText = _extractPlainReceiptText(document);
      if (plainText.isNotEmpty) {
        final textParsed = ReceiptParser.parseWithMetadata(plainText);
        if (textParsed.items.isNotEmpty) {
          final resolvedStore = storeName ?? textParsed.storeName;
          items.addAll(
            resolvedStore != null
                ? textParsed.items.map((it) => it.copyWith(supermarket: resolvedStore))
                : textParsed.items,
          );
          storeName ??= resolvedStore;
          cnpj ??= textParsed.cnpj;
        }
      }
    }

    if (items.isEmpty) {
      throw const SefazParseException(
        'A página da SEFAZ foi acessada, mas não foram encontrados produtos na tabela. O cupom pode ter expirado ou estar no formato resumido.',
      );
    }

    return ReceiptParseResult(
      storeName: storeName,
      cnpj: cnpj,
      nfcKey: nfcKey,
      uf: uf,
      items: items,
    );
  }

  /// Extrai os dados de um item a partir de uma linha de tabela no padrão ENCAT/SVRS
  Item? _parseEncatRow(dom.Element row, String? storeName) {
    // Descrição do Produto (inclui .txtTit2 utilizado pela SEFAZ-RJ e SVRS)
    final descEl = row.querySelector('.txtTit, .txtTit2, .fixo-prod-desc, .prod-desc, span.item-desc');
    final rawName = descEl?.text.trim() ?? '';
    if (rawName.isEmpty) return null;

    final cleanName = _sanitizeProductName(rawName);
    if (cleanName.length < 2) return null;

    // Código de Barras / GTIN / EAN (presente em .RCod ou colunas equivalentes)
    String? extractedBarcode;
    final codEl = row.querySelector('.RCod, .fixo-prod-cod, .prod-cod, td.cod, span.cod');
    if (codEl != null) {
      extractedBarcode = ReceiptParser.extractValidBarcode(codEl.text);
    }
    if (extractedBarcode == null) {
      final codMatch = RegExp(r'(?:C[oó]digo|Cod\.?|EAN|GTIN)\s*:?\s*(\d{8,14})', caseSensitive: false)
          .firstMatch(row.text);
      if (codMatch != null) {
        extractedBarcode = ReceiptParser.extractValidBarcode(codMatch.group(1));
      }
    }

    // Unidade (KG vs UN)
    bool isKg = false;
    final unEl = row.querySelector('.RUN, .fixo-prod-un, .prod-un');
    if (unEl != null) {
      isKg = RegExp(r'\bkg\b', caseSensitive: false).hasMatch(unEl.text);
    }

    // Quantidade
    double quantity = 1.0;
    final qtdEl = row.querySelector('.Rqtd, .fixo-prod-qtd, .prod-qtd');
    if (qtdEl != null) {
      final qtdMatch = RegExp(r'(\d+(?:[.,]\d+)?)').firstMatch(qtdEl.text);
      if (qtdMatch != null) {
        quantity = double.tryParse(qtdMatch.group(1)!.replaceAll(',', '.')) ?? 1.0;
      }
    }

    // Valor Unitário
    double unitPrice = 0.0;
    final vlUnitEl = row.querySelector('.RvlUnit, .fixo-prod-vl-unit, .prod-vl-unit');
    if (vlUnitEl != null) {
      final vlMatch = RegExp(r'(\d+[.,]\d{2})').firstMatch(vlUnitEl.text);
      if (vlMatch != null) {
        unitPrice = double.tryParse(vlMatch.group(1)!.replaceAll(',', '.')) ?? 0.0;
      }
    }

    // Valor Total do Item (caso valor unitário não esteja explícito)
    final valEl = row.querySelector('.valor, .fixo-prod-vl-tot, .prod-total');
    if (valEl != null && unitPrice <= 0.0) {
      final totalMatch = RegExp(r'(\d+[.,]\d{2})').firstMatch(valEl.text);
      if (totalMatch != null) {
        final total = double.tryParse(totalMatch.group(1)!.replaceAll(',', '.')) ?? 0.0;
        if (quantity > 0) {
          unitPrice = double.parse((total / quantity).toStringAsFixed(2));
        } else {
          unitPrice = total;
        }
      }
    }

    if (unitPrice <= 0.0) return null;

    final formattedName = cleanName[0].toUpperCase() + cleanName.substring(1).toLowerCase();

    return Item(
      name: formattedName,
      quantity: quantity,
      unitPrice: unitPrice,
      isKg: isKg,
      category: ItemProvider.suggestCategoryForName(formattedName),
      isBought: true,
      barcode: extractedBarcode,
      supermarket: storeName,
    );
  }

  /// Parser tabular genérico para portais estaduais (ex: SEFAZ-MG #myTable, SP) sem classes ENCAT
  Item? _parseGenericTableRow(dom.Element row, String? storeName) {
    final cells = row.querySelectorAll('td');
    if (cells.length < 2) return null;

    final cellTexts = cells
        .map((c) => c.text.replaceAll(RegExp(r'\s+'), ' ').trim())
        .where((t) => t.isNotEmpty)
        .toList();
    if (cellTexts.length < 2) return null;

    final rowLower = cellTexts.join(' ').toLowerCase();
    if (rowLower.contains('valor total') ||
        rowLower.contains('valor a pagar') ||
        rowLower.contains('forma de pagamento') ||
        rowLower.contains('troco') ||
        rowLower.contains('desconto') ||
        rowLower.contains('tributos') ||
        rowLower.contains('chave de acesso') ||
        rowLower.contains('qtd. total') ||
        rowLower.contains('qtde. total')) {
      return null;
    }

    final priceRegex = RegExp(r'(?:R\$\s*)?(\d{1,5}[.,]\d{2})(?:\s*$|\b)');
    String? rawName;
    double quantity = 1.0;
    double? unitPrice;
    double? totalPrice;
    bool isKg = false;
    String? barcode;

    for (final text in cellTexts) {
      barcode ??= ReceiptParser.extractValidBarcode(text);
      final lower = text.toLowerCase();

      if (RegExp(r'\bkg\b', caseSensitive: false).hasMatch(text)) {
        isKg = true;
      }

      final qtyLabeled = RegExp(
        r'(?:qtde?\.?|qtd)\s*:?\s*(\d+(?:[.,]\d+)?)',
        caseSensitive: false,
      ).firstMatch(text);
      if (qtyLabeled != null) {
        quantity = double.tryParse(qtyLabeled.group(1)!.replaceAll(',', '.')) ?? quantity;
      }

      final unitLabeled = RegExp(
        r'(?:vl\.?\s*unit\.?|unit[aá]rio)\s*:?\s*(?:R\$\s*)?(\d+[.,]\d{2})',
        caseSensitive: false,
      ).firstMatch(text);
      if (unitLabeled != null) {
        unitPrice = double.tryParse(unitLabeled.group(1)!.replaceAll(',', '.'));
      }

      final hasLetters = RegExp(r'[a-zA-ZÀ-ÿ]{3,}').hasMatch(text);
      final isMetaLabel = lower.startsWith('qtde') ||
          lower.startsWith('qtd') ||
          lower.startsWith('un:') ||
          lower.startsWith('un ') ||
          lower == 'un' ||
          lower == 'kg' ||
          lower.startsWith('vl.') ||
          lower.startsWith('vl ') ||
          lower.startsWith('valor') ||
          lower.startsWith('código') ||
          lower.startsWith('codigo') ||
          lower.startsWith('descrição') ||
          lower.startsWith('descricao');

      if (rawName == null && hasLetters && !isMetaLabel) {
        // Remove eventual sufixo "(Código: ...)" ou valores colados no mesmo td
        var candidate = text.replaceAll(RegExp(r'\(C[oó]digo:[^)]*\)', caseSensitive: false), '').trim();
        candidate = _sanitizeProductName(candidate);
        if (candidate.length >= 3) {
          rawName = candidate;
        }
      }

      if (!hasLetters || lower.startsWith('r\$') || lower.contains('vl') || lower.contains('valor')) {
        final pm = priceRegex.allMatches(text);
        if (pm.isNotEmpty) {
          final parsedVal = double.tryParse(pm.last.group(1)!.replaceAll(',', '.'));
          if (parsedVal != null && parsedVal > 0) {
            if (lower.contains('unit')) {
              unitPrice = parsedVal;
            } else {
              totalPrice = parsedVal;
            }
          }
        }
      }

      // Célula pura de quantidade com unidade: "2 UN" ou "1,250 KG"
      final pureQty = RegExp(r'^(\d+(?:[.,]\d+)?)\s*(un|kg|cx|pc|lt|pct)?$', caseSensitive: false)
          .firstMatch(text);
      if (pureQty != null && !text.contains(',') || (pureQty != null && pureQty.group(2) != null)) {
        final q = double.tryParse(pureQty.group(1)!.replaceAll(',', '.'));
        if (q != null && q > 0 && q < 1000) {
          quantity = q;
          if (pureQty.group(2)?.toLowerCase() == 'kg') isKg = true;
        }
      }
    }

    if (rawName == null || rawName.length < 2) return null;
    double finalUnitPrice = unitPrice ?? 0.0;
    if (finalUnitPrice <= 0 && totalPrice != null && totalPrice > 0) {
      finalUnitPrice = quantity > 0
          ? double.parse((totalPrice / quantity).toStringAsFixed(2))
          : totalPrice;
    }
    if (finalUnitPrice <= 0) return null;

    final formattedName = rawName[0].toUpperCase() + rawName.substring(1).toLowerCase();
    return Item(
      name: formattedName,
      quantity: quantity,
      unitPrice: finalUnitPrice,
      isKg: isKg,
      category: ItemProvider.suggestCategoryForName(formattedName),
      isBought: true,
      barcode: barcode,
      supermarket: storeName,
    );
  }

  /// Extrai texto limpo do corpo HTML sem scripts/estilos para fallback de parse
  String _extractPlainReceiptText(dom.Document doc) {
    final body = doc.body;
    if (body == null) return '';
    final clone = body.clone(true);
    for (final noisy in clone.querySelectorAll('script, style, noscript')) {
      noisy.remove();
    }
    final buffer = StringBuffer();
    final rows = clone.querySelectorAll('tr, p, li');
    if (rows.isNotEmpty) {
      for (final el in rows) {
        final line = el.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (line.isNotEmpty) {
          buffer.writeln(line);
        }
      }
    } else {
      buffer.write(clone.text);
    }
    return buffer.toString();
  }

  /// Limpa e normaliza a descrição de um produto
  String _sanitizeProductName(String raw) {
    var name = raw;
    // Remove códigos iniciais como "001 - " ou "12345 "
    name = name.replaceFirst(RegExp(r'^\d+\s*[-–]\s*'), '');
    name = name.replaceAll(RegExp(r'\s+'), ' ').trim();
    return name;
  }

  /// Extrai o nome do estabelecimento do HTML
  String? _extractStoreName(dom.Document doc) {
    final selectors = [
      '.txtTopo',
      '#u20',
      '.titulo',
      '.txtCenter',
      '.nome-fantasia',
      '.estabelecimento',
      '#identificacaoEstabelecimento',
    ];

    for (final sel in selectors) {
      final el = doc.querySelector(sel);
      if (el != null && el.text.trim().isNotEmpty) {
        var text = el.text.trim();
        text = text.replaceAll(RegExp(r'\s+'), ' ');
        if (text.length > 2 && text.length < 80) {
          return text.split(' ').map((w) {
            if (w.isEmpty) return '';
            if (w.length <= 2) return w.toUpperCase();
            return w[0].toUpperCase() + w.substring(1).toLowerCase();
          }).join(' ');
        }
      }
    }
    return null;
  }

  /// Extrai o CNPJ do estabelecimento
  String? _extractCnpj(dom.Document doc) {
    final text = doc.body?.text ?? '';
    final match = RegExp(r'\b(\d{2}\.\d{3}\.\d{3}/\d{4}-\d{2})\b').firstMatch(text);
    if (match != null) {
      return match.group(1);
    }
    final rawMatch = RegExp(r'CNPJ:\s*([\d./-]+)').firstMatch(text);
    if (rawMatch != null) {
      return ReceiptParser.formatCnpj(rawMatch.group(1)!.replaceAll(RegExp(r'\D'), ''));
    }
    return null;
  }
}
