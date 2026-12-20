import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../models/item.dart';
import '../providers/item_provider.dart';
import 'receipt_parser.dart';

/// Informações consolidadas de um produto obtidas via código de barras
class ScannedProductInfo {
  final String barcode;
  final String name;
  final String? brand;
  final String category;
  final String? quantity;
  final String? imageUrl;
  final double? lastPrice;
  final String source; // 'local', 'online', 'community'

  const ScannedProductInfo({
    required this.barcode,
    required this.name,
    this.brand,
    required this.category,
    this.quantity,
    this.imageUrl,
    this.lastPrice,
    required this.source,
  });

  bool get isFromOnline => source == 'online';
}

/// Estado da última consulta de código de barras (útil para feedback claro na UI)
enum BarcodeLookupStatus {
  idle,
  foundLocal,
  foundOnline,
  foundScale,
  notFound,
  networkError,
}

class _HostQueryResult {
  final ScannedProductInfo? product;
  final bool reachable;
  final bool networkError;

  const _HostQueryResult({
    this.product,
    this.reachable = false,
    this.networkError = false,
  });
}

/// Serviço inteligente para identificar produtos a partir do código de barras
/// Consultando histórico local do usuário e bases abertas (Open Food Facts, Open Beauty Facts, Open Products Facts)
/// Estrutura para códigos de barra de balança (açougue, padaria, frios, hortifrúti)
class ScaleBarcodeInfo {
  final String rawBarcode;
  final String baseCode;
  final double? price;
  final double? weightKg;

  const ScaleBarcodeInfo({
    required this.rawBarcode,
    required this.baseCode,
    this.price,
    this.weightKg,
  });
}

class BarcodeLookupService {
  BarcodeLookupService._privateConstructor();
  static final BarcodeLookupService instance = BarcodeLookupService._privateConstructor();

  final Map<String, ScannedProductInfo> _cache = {};
  BarcodeLookupStatus _lastLookupStatus = BarcodeLookupStatus.idle;
  String? _lastLookupMessage;

  BarcodeLookupStatus get lastLookupStatus => _lastLookupStatus;
  String? get lastLookupMessage => _lastLookupMessage;

  static const Duration _apiTimeout = Duration(seconds: 8);
  static const Map<String, String> _requestHeaders = {
    'User-Agent': 'CarrinApp/1.3 (Android; pt-BR; https://github.com/Holopocran/CARRIN)',
    'Accept': 'application/json',
  };

  /// Limpa cache em memória (útil para testes ou forçar nova busca)
  void clearCache() {
    _cache.clear();
    _lastLookupStatus = BarcodeLookupStatus.idle;
    _lastLookupMessage = null;
  }

  /// Identifica o padrão técnico do código de leitura escaneado
  static String identifyBarcodePattern(String raw) {
    final clean = raw.trim();
    if (clean.startsWith('carrin://pair') || clean.contains('carrin.app/pair')) {
      return 'Convite de Lista Compartilhada';
    }
    if (clean.contains('sefaz') || clean.contains('fazenda') || RegExp(r'[?&]p=[0-9]{44}').hasMatch(clean)) {
      return 'Cupom Fiscal NFC-e (SEFAZ)';
    }
    final digits = clean.replaceAll(RegExp(r'\D'), '');
    if (digits.length == 44) {
      return 'Chave de Acesso Danfe/NFC-e';
    }
    if (digits.length == 13) {
      if (digits.startsWith('2')) {
        return 'Etiqueta de Balança (Açougue/Padaria)';
      }
      if (digits.startsWith('789') || digits.startsWith('790')) {
        return 'EAN-13 Brasil (GS1)';
      }
      return 'EAN-13 Internacional';
    }
    if (digits.length == 8) {
      return 'EAN-8 (Compacto)';
    }
    if (digits.length == 12) {
      return 'UPC-A (Importado)';
    }
    if (digits.length == 14) {
      return 'ITF-14 / Caixa Atacado';
    }
    if (clean.startsWith('http://') || clean.startsWith('https://')) {
      return 'QR Code / Link Web';
    }
    return 'Código de Barras (Padrão 1D/2D)';
  }

  /// Extrai informações de etiquetas de balança brasileiras (EAN-13 iniciando com 2).
  /// Padrão GS1 Brasil (Toledo/Filizola): 2 + PLU (5 ou 6 dígitos) + PPPPP (5 dígitos de preço em centavos) + D (dígito verificador).
  ScaleBarcodeInfo? parseScaleBarcode(String barcode) {
    final clean = barcode.replaceAll(RegExp(r'\D'), '');
    if (clean.length == 13 && clean.startsWith('2')) {
      final baseCode = clean.substring(0, 6);
      // Índices 7..11 correspondem aos 5 dígitos de valor antes do dígito verificador (índice 12)
      final valuePart = clean.substring(7, 12);
      final cents = int.tryParse(valuePart);
      final price = (cents != null && cents > 0 && cents <= 99999) ? cents / 100.0 : null;
      return ScaleBarcodeInfo(
        rawBarcode: clean,
        baseCode: baseCode,
        price: price,
      );
    }
    return null;
  }

  /// Retorna imediatamente se o código de barras já estiver em cache ou no histórico local
  ScannedProductInfo? getCachedOrLocal(String barcode, {ItemProvider? itemProvider}) {
    final parsed = Item.parseBarcode(barcode);
    if (parsed == null || parsed.isEmpty) return null;
    final cleanBarcode = ReceiptParser.extractValidBarcode(parsed) ?? parsed;

    if (itemProvider != null) {
      final local = itemProvider.findProductByBarcode(cleanBarcode) ??
          (cleanBarcode != parsed ? itemProvider.findProductByBarcode(parsed) : null);
      if (local != null) {
        final name = (local['name'] as String? ?? '').trim();
        if (name.isNotEmpty) {
          final info = ScannedProductInfo(
            barcode: cleanBarcode,
            name: name,
            category: (local['category'] as String?) ?? ItemProvider.suggestCategoryForName(name),
            lastPrice: (local['price'] as num?)?.toDouble(),
            source: 'local',
          );
          _cache[cleanBarcode] = info;
          _cache[parsed] = info;
          return info;
        }
      }
    }

    return _cache[cleanBarcode] ?? _cache[parsed];
  }

  /// Formata strings em Title Case (primeira letra de cada palavra maiúscula)
  String _toTitleCase(String text) {
    if (text.isEmpty) return text;
    final words = text.toLowerCase().split(' ');
    final capitalized = words.map((w) {
      if (w.isEmpty) return w;
      if (['de', 'da', 'do', 'das', 'dos', 'em', 'com', 'e'].contains(w)) return w;
      return w[0].toUpperCase() + w.substring(1);
    });
    return capitalized.join(' ');
  }

  /// Limpa e formata o nome do produto combinando marca e quantidade se relevante
  String _formatProductName(String rawName, String? brand, String? quantity) {
    String cleanName = rawName.trim();
    if (cleanName.isEmpty && brand != null && brand.isNotEmpty) {
      cleanName = brand;
    }

    cleanName = _toTitleCase(cleanName);

    // Se tiver marca e ela não estiver contida no nome, adiciona suavemente
    if (brand != null && brand.trim().isNotEmpty) {
      final cleanBrand = brand.split(',')[0].trim();
      final normName = cleanName.toLowerCase();
      final normBrand = cleanBrand.toLowerCase();
      if (!normName.contains(normBrand) && cleanBrand.length > 2) {
        cleanName = '$cleanName ${_toTitleCase(cleanBrand)}';
      }
    }

    // Se tiver quantidade/gramatura e não estiver contida no nome, adiciona ao final
    if (quantity != null && quantity.trim().isNotEmpty) {
      final cleanQty = quantity.trim();
      final normName = cleanName.toLowerCase();
      final normQty = cleanQty.toLowerCase();
      if (!normName.contains(normQty)) {
        cleanName = '$cleanName $cleanQty';
      }
    }

    return cleanName.trim();
  }

  Future<_HostQueryResult> _queryOpenFactsHost(
    String host,
    String cleanBarcode,
    http.Client httpClient, {
    ItemProvider? itemProvider,
  }) async {
    try {
      final endpoint = Uri.parse(
        'https://$host/api/v2/product/$cleanBarcode.json?fields=product_name,product_name_pt,generic_name_pt,generic_name,abbreviated_product_name,brands,categories,quantity,image_url',
      );

      final response = await httpClient
          .get(endpoint, headers: _requestHeaders)
          .timeout(_apiTimeout);

      if (response.statusCode == 404) {
        return const _HostQueryResult(reachable: true);
      }

      if (response.statusCode == 200) {
        final decodedBody = utf8.decode(response.bodyBytes, allowMalformed: true);
        final data = jsonDecode(decodedBody);
        if (data is Map<String, dynamic> && data['status'] == 1 && data['product'] != null) {
          final p = data['product'] as Map<String, dynamic>;
          final candidates = [
            p['product_name_pt'] as String?,
            p['product_name'] as String?,
            p['abbreviated_product_name'] as String?,
            p['generic_name_pt'] as String?,
            p['generic_name'] as String?,
            p['brands'] as String?,
          ];
          final rawName = candidates.firstWhere(
            (c) => c != null && c.trim().isNotEmpty,
            orElse: () => null,
          );

          if (rawName != null && rawName.trim().isNotEmpty) {
            final brand = p['brands'] as String?;
            final quantity = p['quantity'] as String?;
            final imageUrl = p['image_url'] as String?;

            final formattedName = _formatProductName(rawName, brand, quantity);
            final suggestedCategory = ItemProvider.suggestCategoryForName(formattedName);

            double? foundPrice;
            if (itemProvider != null) {
              final hist = itemProvider.getPriceHistorySync(formattedName, barcode: cleanBarcode);
              if (hist.isNotEmpty) {
                foundPrice = (hist.last['price'] as num?)?.toDouble();
              }
            }

            return _HostQueryResult(
              reachable: true,
              product: ScannedProductInfo(
                barcode: cleanBarcode,
                name: formattedName,
                brand: brand != null && brand.trim().isNotEmpty
                    ? _toTitleCase(brand.split(',')[0].trim())
                    : null,
                category: suggestedCategory,
                quantity: quantity?.trim(),
                imageUrl: imageUrl,
                lastPrice: foundPrice,
                source: 'online',
              ),
            );
          }
        }
        return const _HostQueryResult(reachable: true);
      }

      return const _HostQueryResult(networkError: true);
    } catch (_) {
      return const _HostQueryResult(networkError: true);
    }
  }

  Future<_HostQueryResult> _queryUpcItemDb(
    String cleanBarcode,
    http.Client httpClient, {
    ItemProvider? itemProvider,
  }) async {
    try {
      final endpoint = Uri.parse(
        'https://api.upcitemdb.com/prod/trial/lookup?upc=$cleanBarcode',
      );
      final response = await httpClient
          .get(endpoint, headers: _requestHeaders)
          .timeout(_apiTimeout);

      if (response.statusCode == 404) {
        return const _HostQueryResult(reachable: true);
      }

      if (response.statusCode == 200) {
        final decodedBody = utf8.decode(response.bodyBytes, allowMalformed: true);
        final data = jsonDecode(decodedBody);
        if (data is Map<String, dynamic> && data['items'] is List) {
          final items = data['items'] as List;
          if (items.isNotEmpty && items.first is Map<String, dynamic>) {
            final item = items.first as Map<String, dynamic>;
            final rawTitle = (item['title'] as String?)?.trim() ?? '';
            final brand = (item['brand'] as String?)?.trim();
            final size = ((item['size'] as String?) ?? (item['weight'] as String?))?.trim();
            final images = item['images'];
            final imageUrl = (images is List && images.isNotEmpty && images.first is String)
                ? images.first as String
                : null;

            if (rawTitle.isNotEmpty) {
              final formattedName = _formatProductName(rawTitle, brand, size);
              final suggestedCategory = ItemProvider.suggestCategoryForName(formattedName);

              double? foundPrice;
              if (itemProvider != null) {
                final hist = itemProvider.getPriceHistorySync(formattedName, barcode: cleanBarcode);
                if (hist.isNotEmpty) {
                  foundPrice = (hist.last['price'] as num?)?.toDouble();
                }
              }

              return _HostQueryResult(
                reachable: true,
                product: ScannedProductInfo(
                  barcode: cleanBarcode,
                  name: formattedName,
                  brand: brand != null && brand.isNotEmpty ? _toTitleCase(brand) : null,
                  category: suggestedCategory,
                  quantity: size,
                  imageUrl: imageUrl,
                  lastPrice: foundPrice,
                  source: 'online',
                ),
              );
            }
          }
        }
        return const _HostQueryResult(reachable: true);
      }

      return const _HostQueryResult(networkError: true);
    } catch (_) {
      return const _HostQueryResult(networkError: true);
    }
  }

  /// Busca informações detalhadas de um produto pelo código de barras.
  /// Consulta cache/histórico local, reconhece etiquetas de balança e consulta em paralelo
  /// Open Food Facts Brasil, Open Beauty Facts, Open Products Facts, Open Food Facts Global e UPCitemdb.
  Future<ScannedProductInfo?> lookup(
    String barcode, {
    ItemProvider? itemProvider,
    http.Client? client,
  }) async {
    _lastLookupStatus = BarcodeLookupStatus.idle;
    _lastLookupMessage = null;

    final parsed = Item.parseBarcode(barcode);
    if (parsed == null || parsed.isEmpty) return null;
    final cleanBarcode = ReceiptParser.extractValidBarcode(parsed) ?? parsed;

    // 1. Etiqueta de balança (açougue/padaria/frios/hortifrúti): usa código base no catálogo local
    //    e evita desperdiçar consultas em bases GS1 globais para códigos internos de loja.
    final scaleInfo = parseScaleBarcode(cleanBarcode);
    if (scaleInfo != null) {
      final localScale = getCachedOrLocal(scaleInfo.baseCode, itemProvider: itemProvider) ??
          getCachedOrLocal(cleanBarcode, itemProvider: itemProvider);
      if (localScale != null) {
        final merged = ScannedProductInfo(
          barcode: cleanBarcode,
          name: localScale.name,
          brand: localScale.brand,
          category: localScale.category,
          quantity: localScale.quantity,
          imageUrl: localScale.imageUrl,
          lastPrice: scaleInfo.price ?? localScale.lastPrice,
          source: localScale.source,
        );
        _cache[cleanBarcode] = merged;
        _lastLookupStatus = BarcodeLookupStatus.foundLocal;
        return merged;
      }

      _lastLookupStatus = BarcodeLookupStatus.foundScale;
      _lastLookupMessage = scaleInfo.price != null
          ? 'Etiqueta de balança (R\$ ${scaleInfo.price!.toStringAsFixed(2).replaceAll('.', ',')}). Digite o nome para salvar no catálogo.'
          : 'Etiqueta de balança detectada. Digite o nome do produto.';
      return null;
    }

    // 2. Verifica cache em memória ou histórico local
    final cached = getCachedOrLocal(cleanBarcode, itemProvider: itemProvider);
    if (cached != null) {
      _lastLookupStatus = cached.isFromOnline
          ? BarcodeLookupStatus.foundOnline
          : BarcodeLookupStatus.foundLocal;
      return cached;
    }

    final httpClient = client ?? http.Client();
    final bool ownsClient = client == null;
    bool anyReachable = false;
    bool anyNetworkError = false;

    try {
      // 3. Onda 1 em paralelo: Open Food Facts Brasil + Beauty + Products (latência menor e melhor cobertura PT-BR)
      final wave1 = await Future.wait([
        _queryOpenFactsHost('br.openfoodfacts.org', cleanBarcode, httpClient, itemProvider: itemProvider),
        _queryOpenFactsHost('world.openbeautyfacts.org', cleanBarcode, httpClient, itemProvider: itemProvider),
        _queryOpenFactsHost('world.openproductsfacts.org', cleanBarcode, httpClient, itemProvider: itemProvider),
      ]);

      ScannedProductInfo? info;
      for (final res in wave1) {
        if (res.reachable) anyReachable = true;
        if (res.networkError) anyNetworkError = true;
        info ??= res.product;
      }

      // 4. Onda 2 (fallback paralelo): Open Food Facts Global + UPCitemdb
      if (info == null) {
        final wave2 = await Future.wait([
          _queryOpenFactsHost('world.openfoodfacts.org', cleanBarcode, httpClient, itemProvider: itemProvider),
          _queryUpcItemDb(cleanBarcode, httpClient, itemProvider: itemProvider),
        ]);
        for (final res in wave2) {
          if (res.reachable) anyReachable = true;
          if (res.networkError) anyNetworkError = true;
          info ??= res.product;
        }
      }

      if (info != null) {
        _cache[cleanBarcode] = info;
        _cache[parsed] = info;
        _lastLookupStatus = BarcodeLookupStatus.foundOnline;
        _lastLookupMessage = null;
        debugPrint('🔍 BarcodeLookup: Produto identificado online -> ${info.name} (${info.category})');
        return info;
      }

      if (anyNetworkError && !anyReachable) {
        _lastLookupStatus = BarcodeLookupStatus.networkError;
        _lastLookupMessage = 'Sem conexão ou tempo esgotado ao consultar APIs de código de barras.';
      } else {
        _lastLookupStatus = BarcodeLookupStatus.notFound;
        _lastLookupMessage = 'Produto não encontrado nas bases online. Digite o nome para salvar localmente.';
      }
      return null;
    } finally {
      if (ownsClient) {
        httpClient.close();
      }
    }
  }
}
