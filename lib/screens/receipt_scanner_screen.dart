import 'dart:io';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:provider/provider.dart';
import '../models/item.dart';
import '../providers/item_provider.dart';
import '../services/receipt_parser.dart';
import '../services/receipt_item_matcher.dart';
import '../services/utils.dart';
import '../services/community_price_service.dart';
import '../services/sefaz_receipt_service.dart';
import '../widgets/sefaz_webview_modal.dart';
import '../widgets/design_motion_widgets.dart';
import 'barcode_scanner_screen.dart';

class ReceiptScannerScreen extends StatefulWidget {
  final List<Item>? cartItemsToCompare;
  final bool isVerificationMode;
  final String? initialQrUrl;

  const ReceiptScannerScreen({
    super.key,
    this.cartItemsToCompare,
    this.isVerificationMode = false,
    this.initialQrUrl,
  });

  @override
  State<ReceiptScannerScreen> createState() => _ReceiptScannerScreenState();
}

class _ReceiptScannerScreenState extends State<ReceiptScannerScreen> {
  final ImagePicker _picker = ImagePicker();
  final TextRecognizer _textRecognizer = TextRecognizer(script: TextRecognitionScript.latin);
  
  bool _isProcessing = false;
  List<Item> _extractedItems = [];
  final Map<int, int?> _manualCartIndexByReceiptPos = {};
  String? _storeName;
  String? _cnpj;
  String? _nfcKey;
  String? _uf;
  String _statusMessage = 'Tire uma foto, escolha da galeria ou escaneie o QR Code NFC-e.';

  void _removeExtractedAt(int index) {
    if (index < 0 || index >= _extractedItems.length) return;
    _extractedItems.removeAt(index);
    final updatedOverrides = <int, int?>{};
    _manualCartIndexByReceiptPos.forEach((key, value) {
      if (key < index) {
        updatedOverrides[key] = value;
      } else if (key > index) {
        updatedOverrides[key - 1] = value;
      }
    });
    _manualCartIndexByReceiptPos
      ..clear()
      ..addAll(updatedOverrides);
  }

  ReceiptItemMatchResult _computeMatchResult(
    ItemProvider provider,
    List<Item> compareList,
  ) {
    return ReceiptItemMatcher.matchItems(
      receiptItems: _extractedItems,
      cartItems: compareList,
      barcodeNameResolver: (bc) => provider.findProductByBarcode(bc)?['name'] as String?,
      manualCartIndexByReceiptPos: _manualCartIndexByReceiptPos.isEmpty
          ? null
          : _manualCartIndexByReceiptPos,
    );
  }

  @override
  void initState() {
    super.initState();
    if (widget.initialQrUrl != null && widget.initialQrUrl!.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        processNfcQrUrl(widget.initialQrUrl!);
      });
    }
  }

  @override
  void dispose() {
    _textRecognizer.close();
    super.dispose();
  }

  double get _totalAmount => _extractedItems.fold(0.0, (sum, it) => sum + (it.unitPrice * it.quantity));

  Future<void> _processImage(ImageSource source) async {
    String? tempPath;
    try {
      final XFile? image = await _picker.pickImage(
        source: source,
        maxWidth: source == ImageSource.camera ? 2048 : null,
        maxHeight: source == ImageSource.camera ? 2048 : null,
        imageQuality: source == ImageSource.camera ? 90 : null,
      );
      if (image == null) return;
      tempPath = image.path;

      setState(() {
        _isProcessing = true;
        _statusMessage = 'Lendo e analisando o cupom fiscal com IA...';
      });

      final inputImage = InputImage.fromFilePath(image.path);
      final RecognizedText recognizedText = await _textRecognizer.processImage(inputImage);

      final ocrLines = <ReceiptOcrLine>[];
      for (final block in recognizedText.blocks) {
        for (final line in block.lines) {
          if (line.text.trim().isEmpty) continue;
          final box = line.boundingBox;
          ocrLines.add(ReceiptOcrLine(
            text: line.text,
            left: box.left,
            top: box.top,
            right: box.right,
            bottom: box.bottom,
          ));
        }
      }

      final parseResult = ocrLines.isNotEmpty
          ? ReceiptParser.parseOcrLines(ocrLines, fallbackRawText: recognizedText.text)
          : ReceiptParser.parseWithMetadata(recognizedText.text);

      setState(() {
        _extractedItems = parseResult.items;
        _manualCartIndexByReceiptPos.clear();
        _storeName = parseResult.storeName ?? _storeName;
        _cnpj = parseResult.cnpj ?? _cnpj;
        _nfcKey = parseResult.nfcKey ?? _nfcKey;
        _uf = parseResult.uf ?? _uf;
        _isProcessing = false;
        if (parseResult.items.isEmpty) {
          _statusMessage = 'Não foi possível identificar itens ou preços claros neste cupom.';
        } else {
          _statusMessage = 'Encontrados ${_extractedItems.length} itens. Toque em um item para editar.';
        }
      });

    } catch (e) {
      setState(() {
        _statusMessage = 'Erro ao processar imagem: $e';
        _isProcessing = false;
      });
    } finally {
      if (tempPath != null &&
          (source == ImageSource.camera ||
              tempPath.contains('/cache/') ||
              tempPath.contains(r'\cache\'))) {
        try {
          final f = File(tempPath);
          if (await f.exists()) {
            await f.delete();
          }
        } catch (_) {}
      }
    }
  }

  Future<void> _scanNfcQrCode() async {
    final scanned = await Navigator.push<String>(
      context,
      MaterialPageRoute(
        builder: (_) => const BarcodeScannerScreen(title: 'Escanear QR Code NFC-e'),
      ),
    );

    if (scanned == null || scanned.isEmpty) return;
    await processNfcQrUrl(scanned);
  }

  Future<void> processNfcQrUrl(String scanned) async {
    final initial = ReceiptParser.parseNfcUrl(scanned);
    if (initial.nfcKey == null && !scanned.startsWith('http')) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('O código lido não corresponde a uma URL de NFC-e válida.')),
        );
      }
      return;
    }

    setState(() {
      _isProcessing = true;
      _nfcKey = initial.nfcKey ?? _nfcKey;
      _cnpj = initial.cnpj ?? _cnpj;
      _uf = initial.uf ?? _uf;
      _statusMessage = 'Consultando SEFAZ (${_uf ?? 'BR'}) e baixando itens da nota...';
    });

    try {
      final sefazResult = await SefazReceiptService.instance.fetchItemsFromQrUrl(scanned);

      if (!mounted) return;

      setState(() {
        _isProcessing = false;
        _extractedItems = sefazResult.items;
        _manualCartIndexByReceiptPos.clear();
        _storeName = sefazResult.storeName ?? _storeName;
        _cnpj = sefazResult.cnpj ?? _cnpj;
        _nfcKey = sefazResult.nfcKey ?? _nfcKey;
        _uf = sefazResult.uf ?? _uf;
        _statusMessage = 'Sucesso! ${_extractedItems.length} produtos carregados diretamente da SEFAZ.';
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('🎉 ${sefazResult.items.length} itens importados diretamente da SEFAZ!'),
          backgroundColor: Colors.green.shade700,
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e) {
      if (!mounted) return;

      // Se a SEFAZ bloqueou com CAPTCHA ou proteção WAF (ex: F5 BIG-IP no RJ),
      // abre o navegador integrado para o usuário liberar a consulta e extrair os produtos
      final bool needsBrowser = e is SefazCaptchaException ||
          e is SefazParseException ||
          e.toString().toLowerCase().contains('captcha') ||
          e.toString().toLowerCase().contains('navegador');

      if (needsBrowser) {
        setState(() {
          _isProcessing = false;
          _statusMessage = 'Abrindo portal da SEFAZ para validação...';
        });

        final webviewResult = await SefazWebViewModal.show(
          context,
          url: scanned,
          nfcKey: _nfcKey,
          uf: _uf,
          cnpjFallback: _cnpj,
        );

        if (webviewResult != null && webviewResult.items.isNotEmpty) {
          if (!mounted) return;
          setState(() {
            _extractedItems = webviewResult.items;
            _manualCartIndexByReceiptPos.clear();
            _storeName = webviewResult.storeName ?? _storeName;
            _cnpj = webviewResult.cnpj ?? _cnpj;
            _nfcKey = webviewResult.nfcKey ?? _nfcKey;
            _uf = webviewResult.uf ?? _uf;
            _statusMessage = 'Sucesso! ${_extractedItems.length} produtos carregados da SEFAZ.';
          });

          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('🎉 ${webviewResult.items.length} itens importados diretamente da SEFAZ!'),
              backgroundColor: Colors.green.shade700,
              behavior: SnackBarBehavior.floating,
            ),
          );
          return;
        }
      }

      if (_storeName == null && _cnpj != null) {
        final resolved = await SefazReceiptService.instance
            .lookupStoreNameByCnpj(_cnpj!)
            .catchError((_) => null);
        if (resolved != null && resolved.isNotEmpty && mounted) {
          _storeName = resolved;
        }
      }

      if (!mounted) return;

      setState(() {
        _isProcessing = false;
        _statusMessage = _storeName != null
            ? 'NFC-e detectada ($_storeName • UF: ${_uf ?? 'BR'}).'
            : 'NFC-e detectada (UF: ${_uf ?? 'BR'}, CNPJ: ${_cnpj ?? '-'}).';
      });

      final bool isCaptcha = e is SefazCaptchaException || e.toString().toLowerCase().contains('captcha');
      final String reason = isCaptcha
          ? 'A SEFAZ do seu estado (${_uf ?? 'BR'}) exigiu validação por CAPTCHA para exibir os itens.'
          : 'Não foi possível baixar os itens diretamente da SEFAZ (${e.toString().replaceAll('Exception: ', '')}).';

      if (!mounted) return;

      showDimmedModalDialog<void>(
        context,
        AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: const Row(
            children: [
              Icon(Icons.qr_code_2, color: Colors.green),
              SizedBox(width: 8),
              Expanded(child: Text('NFC-e Reconhecida')),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_storeName != null) Text('Loja: $_storeName', style: const TextStyle(fontWeight: FontWeight.bold)),
              if (_uf != null) Text('Estado (UF): $_uf', style: const TextStyle(fontWeight: FontWeight.bold)),
              if (_cnpj != null) Text('CNPJ: $_cnpj'),
              const SizedBox(height: 8),
              if (_nfcKey != null) Text('Chave: $_nfcKey', style: const TextStyle(fontSize: 11, color: Colors.grey)),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.amber.shade50,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.amber.shade300),
                ),
                child: Text(
                  reason,
                  style: TextStyle(fontSize: 12.5, color: Colors.amber.shade900),
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                'Deseja tirar uma foto do cupom fiscal para a IA extrair todos os produtos agora?',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Agora não'),
            ),
            ElevatedButton.icon(
              onPressed: () {
                Navigator.pop(context);
                _processImage(ImageSource.camera);
              },
              icon: const Icon(Icons.camera_alt, size: 16),
              label: const Text('Tirar Foto do Cupom'),
            ),
          ],
        ),
      );
    }
  }

  void _editStoreNameDialog() {
    final ctrl = TextEditingController(text: _storeName ?? '');
    showDimmedModalDialog<void>(
      context,
      Builder(
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: const Text('Nome do Estabelecimento'),
          content: TextField(
            controller: ctrl,
            decoration: const InputDecoration(labelText: 'Supermercado / Loja', hintText: 'Ex: Supermercados BH'),
            textCapitalization: TextCapitalization.words,
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancelar')),
            ElevatedButton(
              onPressed: () {
                setState(() {
                  _storeName = ctrl.text.trim().isEmpty ? null : ctrl.text.trim();
                });
                Navigator.pop(ctx);
              },
              child: const Text('Salvar'),
            ),
          ],
        ),
      ),
    );
  }

  void _editItemDialog(int index) {
    final item = _extractedItems[index];
    final provider = Provider.of<ItemProvider>(context, listen: false);
    final cartItems = provider.items.where((it) => it.index != null).toList();
    final nameCtrl = TextEditingController(text: item.name);
    final qtyCtrl = TextEditingController(text: Utils.formatNumber(item.quantity));
    final priceCtrl = TextEditingController(text: Utils.formatCurrencyInput(item.unitPrice));
    final barcodeCtrl = TextEditingController(text: item.barcode ?? '');
    if (priceCtrl.text.isNotEmpty) priceCtrl.selection = TextSelection.collapsed(offset: priceCtrl.text.length);
    String selectedCategory = item.category;

    int selectedMatchTarget = _manualCartIndexByReceiptPos.containsKey(index)
        ? (_manualCartIndexByReceiptPos[index] ?? -1)
        : -2;
    if (selectedMatchTarget >= 0 &&
        !cartItems.any((it) => it.index == selectedMatchTarget)) {
      selectedMatchTarget = -2;
    }

    showDimmedModalDialog<void>(
      context,
      Builder(
        builder: (ctx) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Text('Editar Item do Cupom'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: 'Nome do Produto'),
                  textCapitalization: TextCapitalization.sentences,
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: qtyCtrl,
                        decoration: const InputDecoration(labelText: 'Qtd'),
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: priceCtrl,
                        decoration: const InputDecoration(labelText: 'Preço (R\$)', prefixText: 'R\$ ', hintText: '0,00'),
                        keyboardType: TextInputType.number,
                        inputFormatters: [CurrencyInputFormatter()],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: barcodeCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Código de Barras (EAN)',
                    hintText: 'Ex: 7891000100103',
                    prefixIcon: Icon(Icons.qr_code_2),
                  ),
                  keyboardType: TextInputType.number,
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: ItemProvider.categories.contains(selectedCategory) ? selectedCategory : 'Outros',
                  decoration: const InputDecoration(labelText: 'Categoria'),
                  items: ItemProvider.categories.map((c) => DropdownMenuItem(
                    value: c,
                    child: Text('${ItemProvider.categoryEmojis[c] ?? '📦'} $c'),
                  )).toList(),
                  onChanged: (val) {
                    if (val != null) {
                      setDialogState(() => selectedCategory = val);
                    }
                  },
                ),
                if (cartItems.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  DropdownButtonFormField<int>(
                    initialValue: selectedMatchTarget,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Correspondência na Lista'),
                    items: [
                      const DropdownMenuItem<int>(
                        value: -2,
                        child: Text('🤖 Automático (nome ou EAN)'),
                      ),
                      const DropdownMenuItem<int>(
                        value: -1,
                        child: Text('➕ Adicionar como novo item'),
                      ),
                      ...cartItems.map((it) => DropdownMenuItem<int>(
                            value: it.index!,
                            child: Text(
                              '🔁 Sobrepôr: ${it.name}',
                              overflow: TextOverflow.ellipsis,
                            ),
                          )),
                    ],
                    onChanged: (val) {
                      if (val != null) {
                        setDialogState(() => selectedMatchTarget = val);
                      }
                    },
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancelar'),
            ),
            ElevatedButton(
              onPressed: () {
                final newName = nameCtrl.text.trim();
                final newQty = double.tryParse(qtyCtrl.text.replaceAll(',', '.')) ?? 1.0;
                final newPrice = Utils.parseCurrency(priceCtrl.text);
                final cleanBarcode = Item.parseBarcode(barcodeCtrl.text);

                if (newName.isNotEmpty) {
                  setState(() {
                    _extractedItems[index] = Item(
                      index: item.index,
                      name: newName,
                      quantity: newQty,
                      unitPrice: newPrice,
                      isKg: item.isKg,
                      category: selectedCategory,
                      isBought: item.isBought,
                      barcode: cleanBarcode,
                      supermarket: item.supermarket,
                    );
                    if (selectedMatchTarget == -2) {
                      _manualCartIndexByReceiptPos.remove(index);
                    } else {
                      _manualCartIndexByReceiptPos[index] = selectedMatchTarget;
                    }
                  });
                }
                Navigator.pop(ctx);
              },
              child: const Text('Salvar'),
            ),
          ],
        ),
        ),
      ),
    );
  }

  Future<void> _saveItems() async {
    final provider = Provider.of<ItemProvider>(context, listen: false);
    if (provider.isCurrentMonthFinalized) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Esta lista está finalizada e não pode ser alterada.'),
            backgroundColor: Colors.orange,
          ),
        );
      }
      return;
    }

    final mergeResult = await provider.mergeReceiptItems(
      _extractedItems,
      storeName: _storeName,
      manualCartIndexByReceiptPos: _manualCartIndexByReceiptPos.isEmpty
          ? null
          : _manualCartIndexByReceiptPos,
    );
    final int addedCount = mergeResult.addedCount;
    final int updatedCount = mergeResult.updatedCount;

    // Registra na base da comunidade com selo de Nota Fiscal Verificada
    final marketName = _storeName ?? provider.detectedSupermarket?['name'] ?? CommunityPriceService.defaultStoreName;
    final lat = (provider.detectedSupermarket?['latitude'] as num?)?.toDouble() ?? 
        (marketName == CommunityPriceService.defaultStoreName ? CommunityPriceService.defaultStoreLat : null);
    final lng = (provider.detectedSupermarket?['longitude'] as num?)?.toDouble() ?? 
        (marketName == CommunityPriceService.defaultStoreName ? CommunityPriceService.defaultStoreLng : null);

    for (var item in _extractedItems) {
      if (item.unitPrice > 0) {
        CommunityPriceService.instance.publishPrice(
          productName: item.name,
          price: item.unitPrice,
          supermarketName: marketName,
          category: item.category,
          unit: item.isKg ? 'kg' : 'un',
          latitude: lat,
          longitude: lng,
          submittedBy: provider.activeUserDisplayName,
          verifiedReceipt: true,
        ).catchError((_) => false);
      }
    }

    final String barcodeInfo = mergeResult.preservedBarcodesCount > 0
        ? ' (${mergeResult.preservedBarcodesCount} EANs preservados)'
        : '';

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            addedCount > 0 && updatedCount > 0
                ? '$updatedCount itens da lista sobrepostos e $addedCount novos adicionados$barcodeInfo!'
                : (addedCount > 0
                    ? '$addedCount novos itens salvos na lista$barcodeInfo!'
                    : '$updatedCount itens da lista foram sobrepostos e marcados como comprados$barcodeInfo!'),
          ),
          backgroundColor: Colors.green,
        ),
      );
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<ItemProvider>(context);
    final compareList = (widget.cartItemsToCompare != null &&
            widget.cartItemsToCompare!.isNotEmpty)
        ? widget.cartItemsToCompare!
        : provider.items;
    final matchResult = _computeMatchResult(provider, compareList);
    final int matchedUniqueCount = matchResult.receiptToCartIndex.values.toSet().length;
    final int newItemsCount = _extractedItems.length - matchResult.receiptToCartIndex.length;

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.isVerificationMode ? 'Conferir Cupom Fiscal' : 'Escanear Nota Fiscal'),
        actions: [
          if (_extractedItems.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'Escanear outro cupom',
              onPressed: () {
                setState(() {
                  _extractedItems = [];
                  _manualCartIndexByReceiptPos.clear();
                  _storeName = null;
                  _cnpj = null;
                  _nfcKey = null;
                  _uf = null;
                  _statusMessage = 'Tire uma foto, escolha da galeria ou escaneie o QR Code NFC-e.';
                });
              },
            ),
        ],
      ),
      body: SafeArea(
        child: Column(
        children: [
          if (_isProcessing)
            const Expanded(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 16),
                    Text('Analisando documento (IA)...', style: TextStyle(fontSize: 16)),
                  ],
                ),
              ),
            )
          else if (_extractedItems.isNotEmpty)
            Expanded(
              child: Column(
                children: [
                  // Banner de Estabelecimento Detectado
                  if (_storeName != null || _cnpj != null)
                    Container(
                      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      decoration: BoxDecoration(
                        color: Theme.of(context).cardColor,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: Colors.grey.withValues(alpha: 0.15)),
                      ),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: Theme.of(context).primaryColor.withValues(alpha: 0.1),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.storefront, size: 20),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _storeName ?? 'Estabelecimento',
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                                ),
                                if (_cnpj != null)
                                  Text(
                                    'CNPJ: $_cnpj${_uf != null ? ' • $_uf' : ''}',
                                    style: const TextStyle(fontSize: 11, color: Colors.grey),
                                  ),
                              ],
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.edit_outlined, size: 18),
                            tooltip: 'Editar loja',
                            onPressed: _editStoreNameDialog,
                          ),
                        ],
                      ),
                    ),

                  // Resumo financeiro dos itens extraídos
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.all(16),
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.3),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: Theme.of(context).dividerColor),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '${_extractedItems.length} produtos identificados',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        Text(
                          'Total: ${Utils.formatCurrency(_totalAmount)}',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Theme.of(context).colorScheme.primary,
                            fontSize: 16,
                          ),
                        ),
                      ],
                    ),
                  ),

                  // 🛡️ Mapew Feature: Painel de Conferência Inteligente contra o Carrinho
                  if (widget.isVerificationMode || (widget.cartItemsToCompare != null && widget.cartItemsToCompare!.isNotEmpty)) ...[
                    Builder(builder: (ctx) {
                      final cartList = widget.cartItemsToCompare ?? provider.items;
                      final cartTotal = cartList.fold(0.0, (sum, it) => sum + (it.unitPrice * it.quantity));
                      final diff = _totalAmount - cartTotal;
                      final isHigher = diff > 0.05;
                      final isLower = diff < -0.05;

                      return Container(
                        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: isHigher
                              ? Colors.red.withValues(alpha: 0.1)
                              : (isLower ? Colors.green.withValues(alpha: 0.1) : Colors.blue.withValues(alpha: 0.1)),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: isHigher
                                ? Colors.red.shade400
                                : (isLower ? Colors.green.shade400 : Colors.blue.shade300),
                            width: 1.2,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  isHigher ? Icons.warning_amber_rounded : (isLower ? Icons.savings_outlined : Icons.verified_rounded),
                                  color: isHigher ? Colors.red : (isLower ? Colors.green : Colors.blue),
                                  size: 20,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    isHigher
                                        ? 'Atenção: Cobrança maior que o planejado!'
                                        : (isLower ? 'Parabéns: Total do caixa foi menor!' : 'Conferência de Caixa Perfeita!'),
                                    style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 13,
                                      color: isHigher ? Colors.red.shade900 : (isLower ? Colors.green.shade900 : Colors.blue.shade900),
                                    ),
                                  ),
                                ),
                                Text(
                                  isHigher ? '+ ${Utils.formatCurrency(diff)}' : (isLower ? '- ${Utils.formatCurrency(diff.abs())}' : 'Bateu 100%'),
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                    color: isHigher ? Colors.red : (isLower ? Colors.green : Colors.blue),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              'Seu Carrinho: ${Utils.formatCurrency(cartTotal)}  •  Nota Fiscal: ${Utils.formatCurrency(_totalAmount)}',
                              style: TextStyle(fontSize: 11.5, color: Colors.grey.shade700),
                            ),
                          ],
                        ),
                      );
                    }),
                  ],

                  // Lista de Itens com badge inteligente de correspondência
                  Expanded(
                    child: ListView.builder(
                      physics: const BouncingScrollPhysics(),
                      itemCount: _extractedItems.length,
                      itemBuilder: (context, index) {
                        final item = _extractedItems[index];
                        final subtotal = item.unitPrice * item.quantity;
                        final matchedCartPos = matchResult.receiptToCartIndex[index];
                        final Item? cartMatch = (matchedCartPos != null &&
                                matchedCartPos >= 0 &&
                                matchedCartPos < compareList.length)
                            ? compareList[matchedCartPos]
                            : null;
                        final matchType = matchResult.matchTypes[index];
                        final bool alreadyInList = cartMatch != null;
                        final String? effectiveBarcode =
                            Item.parseBarcode(item.barcode) ??
                                Item.parseBarcode(cartMatch?.barcode) ??
                                provider.findBarcodeForProductName(item.name);
                        final String unitLabel = item.isKg ? 'kg' : 'x';
                        final String barcodeSuffix =
                            (effectiveBarcode != null && effectiveBarcode.isNotEmpty)
                                ? ' • EAN $effectiveBarcode'
                                : '';

                        return Dismissible(
                          key: ValueKey('receipt_item_${index}_${item.name}_${item.barcode ?? ''}'),
                          direction: DismissDirection.endToStart,
                          background: Container(
                            color: Colors.red,
                            alignment: Alignment.centerRight,
                            padding: const EdgeInsets.only(right: 20),
                            child: const Icon(Icons.delete, color: Colors.white),
                          ),
                          onDismissed: (_) {
                            setState(() {
                              _removeExtractedAt(index);
                            });
                          },
                          child: ListTile(
                            leading: CircleAvatar(
                              backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
                              child: Text(
                                ItemProvider.categoryEmojis[item.category] ?? '📦',
                                style: const TextStyle(fontSize: 20),
                              ),
                            ),
                            title: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    item.name,
                                    style: const TextStyle(fontWeight: FontWeight.w600),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                if (alreadyInList) ...[
                                  Builder(builder: (c) {
                                    final priceDiff = item.unitPrice - cartMatch.unitPrice;
                                    final hasDiff = cartMatch.unitPrice > 0 && priceDiff.abs() > 0.05;
                                    final bool isSameName =
                                        Utils.normalize(cartMatch.name) == Utils.normalize(item.name);
                                    final String badgeLabel = isSameName
                                        ? 'Na Lista'
                                        : 'Sobrepõe: ${cartMatch.name}';

                                    return Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: Colors.green.withValues(alpha: 0.12),
                                            borderRadius: BorderRadius.circular(6),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                matchType == ReceiptMatchType.barcode
                                                    ? Icons.qr_code_2
                                                    : Icons.check,
                                                size: 10,
                                                color: Colors.green,
                                              ),
                                              const SizedBox(width: 2),
                                              ConstrainedBox(
                                                constraints: const BoxConstraints(maxWidth: 120),
                                                child: Text(
                                                  badgeLabel,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: const TextStyle(
                                                    fontSize: 9,
                                                    color: Colors.green,
                                                    fontWeight: FontWeight.bold,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        if (hasDiff) ...[
                                          const SizedBox(width: 4),
                                          Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: priceDiff > 0 ? Colors.red.withValues(alpha: 0.15) : Colors.amber.withValues(alpha: 0.2),
                                              borderRadius: BorderRadius.circular(6),
                                            ),
                                            child: Text(
                                              priceDiff > 0 ? 'Cobrou +${Utils.formatCurrency(priceDiff)}' : 'Desconto -${Utils.formatCurrency(priceDiff.abs())}',
                                              style: TextStyle(
                                                fontSize: 8.5,
                                                fontWeight: FontWeight.bold,
                                                color: priceDiff > 0 ? Colors.red.shade800 : Colors.amber.shade900,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    );
                                  }),
                                ]
                                else
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: Theme.of(context).primaryColor.withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Text(
                                      '+ Novo',
                                      style: TextStyle(
                                        fontSize: 9,
                                        color: Theme.of(context).primaryColor,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            subtitle: Text(
                              '${Utils.formatNumber(item.quantity)}$unitLabel ${Utils.formatCurrency(item.unitPrice)} • ${item.category}$barcodeSuffix',
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  Utils.formatCurrency(subtotal),
                                  style: const TextStyle(fontWeight: FontWeight.bold),
                                ),
                                IconButton(
                                  icon: const Icon(Icons.delete_outline, size: 20, color: Colors.grey),
                                  onPressed: () {
                                    setState(() {
                                      _removeExtractedAt(index);
                                    });
                                  },
                                ),
                              ],
                            ),
                            onTap: () => _editItemDialog(index),
                          ),
                        );
                      },
                    ),
                  ),

                  // Botão de Confirmação e Salvamento
                  Padding(
                    padding: const EdgeInsets.all(16.0),
                    child: SizedBox(
                      width: double.infinity,
                      height: 50,
                      child: ElevatedButton.icon(
                        onPressed: _saveItems,
                        icon: const Icon(Icons.check_circle_outline),
                        label: Text(
                          matchedUniqueCount > 0
                              ? 'Salvar: $matchedUniqueCount sobrepõem, $newItemsCount novos'
                              : 'Salvar ${_extractedItems.length} Itens na Lista',
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                        ),
                      ),
                    ),
                  )
                ],
              ),
            )
          else
            Expanded(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(32.0),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.receipt_long, size: 80, color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.6)),
                      const SizedBox(height: 16),
                      Text(
                        _statusMessage,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 32),
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 12,
                        runSpacing: 12,
                        children: [
                          ElevatedButton.icon(
                            onPressed: () => _processImage(ImageSource.camera),
                            icon: const Icon(Icons.camera_alt),
                            label: const Text('Câmera (Foto)'),
                          ),
                          OutlinedButton.icon(
                            onPressed: () => _processImage(ImageSource.gallery),
                            icon: const Icon(Icons.photo_library),
                            label: const Text('Galeria'),
                          ),
                          OutlinedButton.icon(
                            onPressed: _scanNfcQrCode,
                            icon: const Icon(Icons.qr_code_scanner),
                            label: const Text('QR Code NFC-e'),
                          ),
                        ],
                      )
                    ],
                  ),
                ),
              ),
            )
        ],
      ),
    ),
  );
}
}
