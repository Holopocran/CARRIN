import 'dart:convert';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/item.dart';
import '../models/sync_operation.dart';
import '../services/user_sheets_service.dart';
import '../services/notification_service.dart';
import '../services/utils.dart';
import '../services/database_helper.dart';
import '../services/auth_service.dart';
import '../services/quick_summary_service.dart';
import '../services/location_service.dart';
import '../services/community_price_service.dart';
import '../services/shared_list_service.dart';
import '../services/shared_list_sync_service.dart';
import '../services/receipt_item_matcher.dart';

/// Resultado consolidado da mesclagem de uma nota fiscal na lista ativa.
class ReceiptMergeResult {
  final int addedCount;
  final int updatedCount;
  final int preservedBarcodesCount;

  const ReceiptMergeResult({
    required this.addedCount,
    required this.updatedCount,
    this.preservedBarcodesCount = 0,
  });
}

/// Resumo de uma lista/mês disponível como origem para exportação de itens.
class MonthExportSummary {
  final String title;
  final int itemCount;
  final int barcodeCount;
  final double total;
  final bool isFinalized;
  final bool isMostComplete;

  const MonthExportSummary({
    required this.title,
    required this.itemCount,
    required this.barcodeCount,
    required this.total,
    this.isFinalized = false,
    this.isMostComplete = false,
  });
}

/// Main state management provider for the application.
/// 
/// Coordinates data flow between [UserSheetsService] (cloud), [SharedPreferences] (local cache),
/// and the UI. Handles item CRUD, month management, and background synchronization.
class ItemProvider with ChangeNotifier {
  late final Future<void> initialization;

  static const List<String> defaultEssentialItems = [
    'Arroz',
    'Feijão',
    'Açúcar',
    'Café',
    'Sal',
    'Óleo de Soja',
    'Macarrão',
    'Molho de Tomate',
    'Farinha de Trigo',
    'Pipoca',
    'Farinha de Mandioca',
    'Fubá',
    'Creme de Leite',
    'Leite Condensado',
    'Milho em conserva',
    'Ervilha em conserva',
    'Atum em lata',
    'Sardinha em lata',
    'Leite',
    'Ovos',
    'Manteiga',
    'Margarina',
    'Queijo Muçarela',
    'Presunto',
    'Peito de Peru',
    'Frango',
    'Carne Moída',
    'Iogurte',
    'Cebola',
    'Alho',
    'Batata',
    'Tomate',
    'Cenoura',
    'Banana',
    'Maçã',
    'Laranja',
    'Alface',
    'Limão',
    'Pão de Forma',
    'Pão Francês',
    'Biscoito Cream Cracker',
    'Biscoito Recheado',
    'Papel Higiênico',
    'Sabonete',
    'Creme Dental',
    'Shampoo',
    'Condicionador',
    'Desodorante',
    'Fio Dental',
    'Algodão',
    'Detergente',
    'Sabão em Pó',
    'Amaciante',
    'Desinfetante',
    'Água Sanitária',
    'Esponja de Cozinha',
    'Lã de Aço',
    'Sabão em Barra',
    'Sacos de Lixo',
    'Papel Toalha',
    'Guardanapo',
  ];

  String? _activeUserEmail;
  String? get activeUserEmail => _activeUserEmail;
  bool _isReloadingUserData = false;
  String? _lastSyncError;
  String? get lastSyncError => _lastSyncError;

  String? _customSpreadsheetId;
  String? get customSpreadsheetId => _customSpreadsheetId;
  bool get hasCustomSpreadsheet => _customSpreadsheetId != null && _customSpreadsheetId!.isNotEmpty;

  String _activeUserDisplayName = 'Convidado';
  String _activeUserPhotoUrl = 'supermarket_cart';

  String get activeUserDisplayName => _activeUserDisplayName;
  String get activeUserPhotoUrl => _activeUserPhotoUrl;

  bool get isActiveUserOffline {
    if (_activeUserEmail == null) return true;
    return _activeUserEmail!.endsWith('@offline') || _activeUserEmail!.contains('@offline');
  }

  bool get isSyncEnabled {
    return AuthService().isSignedIn && _activeUserEmail != null && !isActiveUserOffline;
  }

  String get _userPrefsPrefix {
    if (_activeUserEmail == null || _activeUserEmail!.trim().isEmpty) return 'guest';
    return _activeUserEmail!.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '_');
  }

  // --- Módulos: Mercados & GPS ---
  List<Map<String, dynamic>> _supermarkets = [];
  List<Map<String, dynamic>> get supermarkets => _supermarkets;
  Map<String, dynamic>? _detectedSupermarket;
  Map<String, dynamic>? get detectedSupermarket => _detectedSupermarket;
  String? _selectedSupermarketFilter;
  String? get selectedSupermarketFilter => _selectedSupermarketFilter;
  bool _isDetectingLocation = false;
  bool get isDetectingLocation => _isDetectingLocation;

  // --- Módulo: Finalidade do Carrinho (Purpose) ---
  String _currentMonthPurpose = 'geral'; // 'geral', 'abastecimento', 'conveniencia', 'churrasco'
  String get currentMonthPurpose => _currentMonthPurpose;

  // --- Módulo: Metas & Travas Orçamentárias por Categoria ---
  Map<String, double> _categoryCaps = {};
  Map<String, double> get categoryCaps => _categoryCaps;

  // --- Módulo: Workspace (Meu Carrinho vs Família) ---
  String _currentWorkspace = 'personal'; // 'personal' or 'family'
  String get currentWorkspace => _currentWorkspace;
  bool get isFamilyWorkspace => _currentWorkspace == 'family';

  // --- Módulo: Interação com o Gráfico de Análises ---
  bool _isInteractingWithChart = false;
  bool get isInteractingWithChart => _isInteractingWithChart;

  void setInteractingWithChart(bool value) {
    if (_isInteractingWithChart != value) {
      _isInteractingWithChart = value;
      notifyListeners();
    }
  }

  ItemProvider() {
    initialization = _initProvider();
  }

  final DatabaseHelper _dbHelper = DatabaseHelper.instance;

  Future<void> _updateActiveUserMetadata() async {
    final email = _activeUserEmail;
    if (email == null || email.isEmpty) {
      _activeUserDisplayName = 'Convidado';
      _activeUserPhotoUrl = 'supermarket_cart';
      _safeNotify();
      return;
    }

    // 1. Sempre dar preferência ao usuário ativo logado no Google se o e-mail for o mesmo
    final googleUser = AuthService().currentUser;
    if (googleUser != null && googleUser.email.trim().toLowerCase() == email.trim().toLowerCase()) {
      _activeUserDisplayName = googleUser.displayName ?? '';
      _activeUserPhotoUrl = googleUser.photoUrl ?? '';
      _safeNotify();
      return;
    }
    
    // 2. Se não estiver logado no momento (ou for offline), busca nas contas salvas
    final prefs = await SharedPreferences.getInstance();
    final String? accountsJson = prefs.getString('saved_google_accounts');
    if (accountsJson != null) {
      try {
        final List<dynamic> decoded = jsonDecode(accountsJson);
        for (var e in decoded) {
          final map = Map<String, dynamic>.from(e);
          final accEmail = map['email']?.toString() ?? '';
          if (accEmail.trim().toLowerCase() == email.trim().toLowerCase()) {
            _activeUserDisplayName = map['displayName']?.toString() ?? 'Meu Perfil';
            final savedPhoto = map['photoUrl']?.toString();
            if (!email.endsWith('@offline') && (savedPhoto == null || savedPhoto.isEmpty)) {
              _activeUserPhotoUrl = '';
            } else {
              _activeUserPhotoUrl = savedPhoto ?? 'supermarket_cart';
            }
            _safeNotify();
            return;
          }
        }
      } catch (e) {
        debugPrint('Erro ao ler metadados do usuário ativo: $e');
      }
    }

    // 3. Fallback final se não achar em lugar nenhum
    _activeUserDisplayName = email.split('@').first;
    _activeUserPhotoUrl = email.endsWith('@offline') ? 'supermarket_cart' : '';
    _safeNotify();
  }

  Future<void> _loadWorkspacePreference() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedWs = prefs.getString('active_workspace_$_userPrefsPrefix');
      if (savedWs == 'personal' || savedWs == 'family') {
        _currentWorkspace = savedWs!;
      } else {
        _currentWorkspace = 'personal';
      }
    } catch (_) {}
  }

  Future<void> _initProvider() async {
    final prefs = await SharedPreferences.getInstance();
    
    // Recupera a conta ativa salva. Se não houver, tenta usar a logada no Google.
    _activeUserEmail = prefs.getString('active_user_email');
    if (_activeUserEmail == null || _activeUserEmail!.isEmpty) {
      if (AuthService().currentUser != null) {
        _activeUserEmail = AuthService().currentUser?.email;
        if (_activeUserEmail != null) {
          await prefs.setString('active_user_email', _activeUserEmail!);
        }
      }
    }

    // Configura o banco de dados correspondente antes de qualquer operação
    DatabaseHelper.changeUser(_activeUserEmail);
    _service.setActiveUserEmail(_activeUserEmail);
    _customSpreadsheetId = await _service.getCustomSpreadsheetId();
    await _updateActiveUserMetadata();
    await _loadWorkspacePreference();

    await _checkAndMigrateToSqlite();
    await _dbHelper.recoverAndConsolidateUserData();
    await _loadBarcodeCatalog();
    await _loadDirtyMonths();
    await loadSyncQueue(force: true);
    await purgeObsoleteSyncOperations();
    
    // Carrega configurações e listas locais IMEDIATAMENTE antes de serviços pesados
    await loadAnimationSettings();
    await loadEssentialItems();
    await _loadFullPriceHistory();

    try {
      final initialLocalMonths = await _dbHelper.getMonthsByWorkspace(_currentWorkspace);
      if (initialLocalMonths.isNotEmpty) {
        _months = List.from(initialLocalMonths);
        final summaries = await _dbHelper.getMonthsSummaries();
        _cachedSummary.addAll(summaries);
        final target = findVigentMonth(_months) ?? _months.last;
        final initialItems = await _dbHelper.getItems(target);
        _items = initialItems;
        _itemsCache[target] = List<Item>.from(initialItems);
        _service.setCurrentTitle(target);
        _isLoading = false;
        _safeNotify();
        _updateNotification();
      }
    } catch (e) {
      debugPrint('Aviso na carga rápida inicial do SQLite: $e');
    }

    await loadSupermarkets();
    await CommunityPriceService.instance.init();
    detectNearbySupermarket(notify: false);

    // Se a sincronização estiver ativada, processa a fila de sync pendente ANTES de ler da nuvem
    if (isSyncEnabled && _syncQueue.isNotEmpty) {
      await processSyncQueue();
    }
    
    // Escuta mudanças na autenticação
    AuthService().addListener(_handleAuthChange);
    
    // Dispara a carga de dados iniciais sem apagar ou reabrir o mesmo banco em duplicidade
    final googleUser = AuthService().currentUser;
    if (AuthService().isSignedIn && googleUser != null) {
      await _saveAccountToRecents(googleUser.email, googleUser.displayName ?? '', googleUser.photoUrl);
      final bool isDifferentGoogleUser = !isActiveUserOffline &&
          (_activeUserEmail == null ||
              _activeUserEmail!.trim().toLowerCase() != googleUser.email.trim().toLowerCase());
      if (isDifferentGoogleUser) {
        await _handleAuthChange();
      } else {
        await _updateActiveUserMetadata();
        if (_months.isNotEmpty) {
          await loadMonthMetadata(_service.currentMonthTitle);
          await startSyncListeningForMonth(_service.currentMonthTitle);
        }
        if (isSyncEnabled) {
          _runBackgroundUserDataSync();
        }
      }
    } else {
      await _loadMonths();
      await _loadDashboardData();
      if (_months.isNotEmpty) {
        final target = findVigentMonth(_months) ?? _months.last;
        await _switchMonth(target);
      }
    }

    // Processa lista importada via JSON se existir
    await _checkImportedJsonList();
  }

  Future<void> _checkImportedJsonList() async {
    final prefs = await SharedPreferences.getInstance();
    final List<String>? imported = prefs.getStringList('imported_json_list');
    if (imported == null || imported.isEmpty) return;

    debugPrint('🔍 ItemProvider: Processando ${imported.length} itens importados via JSON...');
    
    // Se não houver meses, cria o mês atual primeiro
    if (_months.isEmpty) {
      await createNewMonth(realCurrentMonthName, false);
    }


    for (var name in imported) {
      final newItem = Item(
        index: _items.length + 7,
        name: name,
        quantity: 1,
        unitPrice: 0,
        category: 'Outros',
        isBought: false,
      );
      await addItem(newItem);
    }

    // Limpa a lista para não importar de novo no próximo boot
    await prefs.remove('imported_json_list');
    debugPrint('🔍 ItemProvider: Importação concluída com sucesso!');
  }

  Future<void> _handleAuthChange() async {
    final user = AuthService().currentUser;
    final prefs = await SharedPreferences.getInstance();
    
    if (user != null) {
      // Salva o usuário atual na lista de contas recentes
      await _saveAccountToRecents(user.email, user.displayName ?? '', user.photoUrl);

      final bool sameActiveUser = _activeUserEmail != null &&
          _activeUserEmail!.trim().toLowerCase() == user.email.trim().toLowerCase();

      // Se já estamos usando esta mesma conta com dados locais carregados, não zera o estado em memória
      if (sameActiveUser && _months.isNotEmpty) {
        _service.setActiveUserEmail(_activeUserEmail);
        await _updateActiveUserMetadata();
        if (isSyncEnabled) {
          _runBackgroundUserDataSync();
        }
        return;
      }

      // Sempre que um usuário loga no Google, torna essa conta a ativa
      _activeUserEmail = user.email;
      await prefs.setString('active_user_email', _activeUserEmail!);
      DatabaseHelper.changeUser(_activeUserEmail);
      _service.setActiveUserEmail(_activeUserEmail);
      await _updateActiveUserMetadata();
      await _reloadUserData();
    } else {
      // Usuário deslogado do Google. Sincronização em nuvem é desativada.
      // O usuário pode continuar vendo os dados locais.
      await _updateActiveUserMetadata();
      _safeNotify();
    }
  }

  Future<void> switchActiveUserEmail(String email) async {
    if (_activeUserEmail?.toLowerCase() == email.toLowerCase()) return;
    
    _activeUserEmail = email;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('active_user_email', email);
    
    // Altera o banco local
    DatabaseHelper.changeUser(email);
    _service.setActiveUserEmail(email);
    await _updateActiveUserMetadata();
    
    // Recarrega os dados locais
    await _reloadUserData();
  }

  Future<void> enableOfflineMode({String? displayName, String? photoUrl}) async {
    final prefs = await SharedPreferences.getInstance();
    
    _activeUserEmail = 'offline@offline';
    await prefs.setString('active_user_email', _activeUserEmail!);
    
    // Salva o perfil local na lista de contas recentes
    await _saveAccountToRecents(_activeUserEmail!, displayName ?? 'Meu Perfil', photoUrl ?? 'supermarket_cart');
    
    DatabaseHelper.changeUser(_activeUserEmail);
    _service.setActiveUserEmail(_activeUserEmail);
    await _updateActiveUserMetadata();
    
    await _reloadUserData();
  }

  Future<void> createOfflineProfile(String email, String displayName, [String? photoUrl]) async {
    final prefs = await SharedPreferences.getInstance();
    
    _activeUserEmail = email;
    await prefs.setString('active_user_email', email);
    
    // Salva o perfil local na lista de contas recentes
    await _saveAccountToRecents(email, displayName, photoUrl ?? 'supermarket_cart');
    
    DatabaseHelper.changeUser(email);
    _service.setActiveUserEmail(email);
    await _updateActiveUserMetadata();
    await _reloadUserData();
  }

  Future<void> updateOfflineProfile(String email, String displayName, String photoUrl) async {
    final prefs = await SharedPreferences.getInstance();
    final String? accountsJson = prefs.getString('saved_google_accounts');
    if (accountsJson == null) return;
    
    try {
      final List<dynamic> decoded = jsonDecode(accountsJson);
      final List<Map<String, dynamic>> accounts = decoded.map((e) => Map<String, dynamic>.from(e)).toList();
      
      bool updated = false;
      for (var acc in accounts) {
        if (acc['email']?.toString().trim().toLowerCase() == email.trim().toLowerCase()) {
          acc['displayName'] = displayName.trim();
          acc['photoUrl'] = photoUrl.trim();
          updated = true;
          break;
        }
      }
      
      if (updated) {
        await prefs.setString('saved_google_accounts', jsonEncode(accounts));
        if (_activeUserEmail?.trim().toLowerCase() == email.trim().toLowerCase()) {
          await _updateActiveUserMetadata();
        }
        _safeNotify();
      }
    } catch (e) {
      debugPrint('Erro ao atualizar perfil offline: $e');
    }
  }

  Future<void> removeSavedAccount(String email) async {
    debugPrint('🔍 removeSavedAccount: Iniciando para $email');
    final prefs = await SharedPreferences.getInstance();
    
    // 1. Remove from saved accounts list
    final String? accountsJson = prefs.getString('saved_google_accounts');
    if (accountsJson != null) {
      try {
        final List<dynamic> decoded = jsonDecode(accountsJson);
        final List<Map<String, dynamic>> accounts = decoded.map((e) => Map<String, dynamic>.from(e)).toList();
        accounts.removeWhere((acc) => acc['email']?.toString().trim().toLowerCase() == email.trim().toLowerCase());
        await prefs.setString('saved_google_accounts', jsonEncode(accounts));
      } catch (e) {
        debugPrint('Erro ao remover conta da lista salva: $e');
      }
    }
    debugPrint('🔍 removeSavedAccount: Passo 1 concluído (lista de contas atualizada)');
    
    // 2. Remove profile keys
    final keys = prefs.getKeys();
    final safeEmail = email.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '_');
    final keysToRemove = keys.where((k) => k.endsWith('_$safeEmail')).toList();
    for (var key in keysToRemove) {
      await prefs.remove(key);
    }
    debugPrint('🔍 removeSavedAccount: Passo 2 concluído (chaves removidas)');
    
    // 3. Sign out of Google if the removed account is the active Google session
    final googleUser = AuthService().currentUser;
    if (googleUser != null && googleUser.email.trim().toLowerCase() == email.trim().toLowerCase()) {
      await AuthService().signOut();
    }
    debugPrint('🔍 removeSavedAccount: Passo 3 concluído (desconectado do Google)');
    
    // If the removed account is the active one, switch to guest first, then delete the database
    final bool isActive = _activeUserEmail?.trim().toLowerCase() == email.trim().toLowerCase();
    debugPrint('🔍 removeSavedAccount: isActive = $isActive');
    if (isActive) {
      _activeUserEmail = null;
      await prefs.remove('active_user_email');
      
      // Ensure the database is completely closed before any change or delete operation
      debugPrint('🔍 removeSavedAccount: Fechando banco de dados...');
      await DatabaseHelper.closeDatabase();
      debugPrint('🔍 removeSavedAccount: Banco fechado. Deletando banco de dados anterior...');
      
      // Deleta o banco de dados de forma síncrona (seguro agora que usa operações puras de File)
      await DatabaseHelper.deleteUserDatabase(email);
      debugPrint('🔍 removeSavedAccount: Banco anterior deletado. Mudando de usuário...');
      
      DatabaseHelper.changeUser(null);
      await _updateActiveUserMetadata();
      
      debugPrint('🔍 removeSavedAccount: Recarregando dados do usuário...');
      await _reloadUserData();
      debugPrint('🔍 removeSavedAccount: Dados recarregados.');
    } else {
      await _updateActiveUserMetadata();
      _safeNotify();
      
      // Deleta o banco não ativo de forma síncrona
      debugPrint('🔍 removeSavedAccount: Deletando banco de dados não ativo...');
      await DatabaseHelper.deleteUserDatabase(email);
      debugPrint('🔍 removeSavedAccount: Banco não ativo deletado.');
    }
    debugPrint('🔍 removeSavedAccount: Finalizado com sucesso.');
  }

  Future<void> removeAllSavedAccounts() async {
    final prefs = await SharedPreferences.getInstance();
    final String? accountsJson = prefs.getString('saved_google_accounts');
    List<String> emails = [];
    if (accountsJson != null) {
      try {
        final List<dynamic> decoded = jsonDecode(accountsJson);
        for (var e in decoded) {
          final map = Map<String, dynamic>.from(e);
          final email = map['email']?.toString();
          if (email != null && email.isNotEmpty) {
            emails.add(email);
          }
        }
      } catch (e) {
        debugPrint('Erro ao obter emails das contas salvas: $e');
      }
    }
    
    // Se a lista de contas salvas estiver vazia, mas houver um e-mail ativo, garanta que ele seja incluído
    if (emails.isEmpty && _activeUserEmail != null && _activeUserEmail!.isNotEmpty) {
      emails.add(_activeUserEmail!);
    }

    // Remove todas as contas salvas uma por uma (deleta arquivos do SQLite, chaves e desloga)
    for (var email in emails) {
      await removeSavedAccount(email);
    }

    // Garante que o Google esteja desconectado
    await AuthService().signOut();

    // Reseta estado local
    _activeUserEmail = null;
    await prefs.remove('active_user_email');
    await prefs.remove('saved_google_accounts');
    DatabaseHelper.changeUser(null);
    await _updateActiveUserMetadata();
    await _reloadUserData();
  }

  Future<void> forceReload() async {
    await _reloadUserData();
  }

  /// Sets a custom Google Spreadsheet by URL or ID and reloads all data.
  Future<void> setCustomSpreadsheet(String? input) async {
    await initialization;
    await _service.setCustomSpreadsheetId(input);
    _customSpreadsheetId = await _service.getCustomSpreadsheetId();
    _service.reset();
    _service.setActiveUserEmail(_activeUserEmail);

    _itemsCache.clear();
    _cachedSummary.clear();
    _badgeInfoCache.clear();
    _safeNotify();

    if (isSyncEnabled) {
      await _service.init();
      await _loadMonths();
      await _loadFullPriceHistory();
      if (_months.isNotEmpty) {
        final target = findVigentMonth(_months) ?? _months.last;
        await _switchMonth(target);
      }
    } else {
      await _loadMonths();
    }
  }

  /// Resets back to the default CARRIN spreadsheet in Google Drive.
  Future<void> resetToDefaultSpreadsheet() async {
    await setCustomSpreadsheet(null);
  }

  Future<void> _reloadUserData() async {
    if (_isReloadingUserData) return;
    _isReloadingUserData = true;

    try {
      _lastSyncError = null;
      _service.reset();
      _service.setActiveUserEmail(_activeUserEmail);
      _customSpreadsheetId = await _service.getCustomSpreadsheetId();

      // Limpa os caches temporários em memória da conta anterior
      _itemsCache.clear();
      _cachedSummary.clear();
      _priceHistoryCache.clear();
      _barcodeToHistoryCache.clear();
      _nameToBarcodeCache.clear();
      _barcodeCatalogCache.clear();
      _deletedItemKeysCache.clear();
      _localMutationVersion.clear();
      _dirtyMonths.clear();
      _badgeInfoCache.clear();
      _items = [];
      _months = [];
      _dashboardData = {
        'budget': 0.0,
        'total': 0.0,
        'balance': 0.0,
        'totalItems': 0.0,
        'boughtItems': 0.0,
      };

      // Auto-recupera e consolida listas antes de ler do SQLite
      await _loadWorkspacePreference();
      await _dbHelper.recoverAndConsolidateUserData();
      await _loadBarcodeCatalog();
      await _loadDirtyMonths();

      // Carrega as configurações locais da conta atual instantaneamente
      await loadAnimationSettings();
      await loadEssentialItems();
      await _loadFullPriceHistory();
      
      // Carrega meses e resumos locais (SQLite) sem bloquear esperando rede
      try {
        final localMonths = await _dbHelper.getMonthsByWorkspace(_currentWorkspace);
        if (localMonths.isNotEmpty) {
          _months = localMonths;
          final summaries = await _dbHelper.getMonthsSummaries();
          _cachedSummary.addAll(summaries);
          final currentName = realCurrentMonthName;
          if (_cachedSummary.containsKey(currentName)) {
            _dashboardData = _cachedSummary[currentName]!;
          }
        }
      } catch (e) {
        debugPrint('Erro ao ler meses locais no reload: $e');
      }
      
      if (_months.isNotEmpty) {
        final target = findVigentMonth(_months) ?? _months.last;
        await _switchMonth(target);
      } else {
        _safeNotify();
      }
      
      // Sincronização em nuvem é disparada em background para não travar o login do usuário
      if (isSyncEnabled) {
        _runBackgroundUserDataSync();
      }
    } finally {
      _isReloadingUserData = false;
    }
  }

  void _runBackgroundUserDataSync() async {
    try {
      await _dbWriteChain;
      await _service.init();
      if (!_isSyncQueueLoaded) {
        await loadSyncQueue();
      }
      await purgeObsoleteSyncOperations();
      if (_syncQueue.isNotEmpty) {
        await processSyncQueue();
      }
      final hadNoMonths = _months.isEmpty;
      await _loadMonths();
      if (_months.isNotEmpty && (hadNoMonths || !_months.contains(_service.currentMonthTitle))) {
        final target = findVigentMonth(_months) ?? _months.last;
        await _switchMonth(target);
      }
      await _loadDashboardData(force: true);
    } catch (e) {
      debugPrint('Erro na sincronização em background pós-login: $e');
    }
  }

  Future<void> _saveAccountToRecents(String email, String displayName, String? photoUrl) async {
    final prefs = await SharedPreferences.getInstance();
    final String? accountsJson = prefs.getString('saved_google_accounts');
    List<Map<String, dynamic>> accounts = [];
    
    if (accountsJson != null) {
      try {
        final List<dynamic> decoded = jsonDecode(accountsJson);
        accounts = decoded.map((e) => Map<String, dynamic>.from(e)).toList();
      } catch (e) {
        debugPrint('Erro ao decodificar contas salvas: $e');
      }
    }
    
    // Remove se já existe para re-inserir no topo
    accounts.removeWhere((acc) => acc['email']?.toString().trim().toLowerCase() == email.trim().toLowerCase());
    
    accounts.insert(0, {
      'email': email.trim(),
      'displayName': displayName.trim(),
      'photoUrl': photoUrl ?? '',
      'isOffline': email.endsWith('@offline'),
    });
    
    // Limita às últimas 5 contas
    if (accounts.length > 5) {
      accounts = accounts.sublist(0, 5);
    }
    
    await prefs.setString('saved_google_accounts', jsonEncode(accounts));
  }

  /// List of pending offline sync operations.
  List<SyncOperation> _syncQueue = [];
  bool _isProcessingQueue = false;
  String? _inFlightSyncOpId;
  int _syncOpSeq = 0;

  List<SyncOperation> get syncQueue => _syncQueue;
  int get pendingSyncCount => _syncQueue.length;
  bool get hasPendingSync => _syncQueue.isNotEmpty;
  bool get isProcessingQueue => _isProcessingQueue;

  bool _isSyncQueueLoaded = false;
  bool get isSyncQueueLoaded => _isSyncQueueLoaded;

  Future<void> _checkAndMigrateToSqlite() async {
    final prefs = await SharedPreferences.getInstance();
    final bool migrationDone = prefs.getBool('sqlite_migration_done') ?? false;
    
    if (migrationDone) return;

    debugPrint('Primeira inicialização após atualização. Limpando cache legado para iniciar modo usuário limpo...');
    
    for (var k in prefs.getKeys()) {
      if (k.startsWith('cache_')) {
        await prefs.remove(k);
      }
    }

    await prefs.setBool('sqlite_migration_done', true);
    debugPrint('Migração concluída com segurança.');
  }

  Future<void> loadSyncQueue({bool force = false}) async {
    if (_isSyncQueueLoaded && !force) return;
    try {
      _syncQueue = await _dbHelper.getSyncQueue();
      await purgeObsoleteSyncOperations();
    } catch (e) {
      debugPrint('Erro ao carregar fila de sync do SQLite: $e');
    }
    _isSyncQueueLoaded = true;
    _safeNotify();
  }

  /// Remove operações pendentes na fila que apontam para meses que não existem mais localmente no SQLite
  /// ou operações que já foram resolvidas localmente (como delete_month).
  Future<void> purgeObsoleteSyncOperations() async {
    try {
      final allMonths = await _dbHelper.getMonthsList();
      final initialCount = _syncQueue.length;
      _syncQueue.removeWhere((op) {
        // 1. Operações de delete_month não devem ficar na fila offline (o mês já não existe localmente)
        if (op.type == 'delete_month') {
          debugPrint('🧹 Purgando operação de delete_month da fila: ${op.month}');
          return true;
        }

        // 2. Renomeação de mês: válida se o novo nome ainda existir localmente
        if (op.type == 'rename_month') {
          final newTitle = op.payload['newTitle'] as String?;
          if (newTitle != null && allMonths.contains(newTitle)) {
            return false;
          }
        }

        // 3. Qualquer operação cujo mês não existe mais localmente no SQLite é obsoleta
        if (!allMonths.contains(op.month)) {
          debugPrint('🧹 Purgando operação de sync obsoleta para mês apagado: ${op.type} (${op.month})');
          return true;
        }

        return false;
      });

      if (_syncQueue.length != initialCount) {
        await _saveSyncQueue();
        if (_syncQueue.isEmpty) {
          _lastSyncError = null;
        }
        _safeNotify();
      }
    } catch (e) {
      debugPrint('Erro ao purgar operações obsoletas de sync: $e');
    }
  }

  /// Limpa toda a fila de sincronização offline sob demanda
  Future<void> clearSyncQueue() async {
    _syncQueue.clear();
    await _saveSyncQueue();
    _lastSyncError = null;
    _safeNotify();
  }

  Future<void> _saveSyncQueue() async {
    final snapshot = List<SyncOperation>.from(_syncQueue);
    await _enqueueDbWrite(() async {
      try {
        await _dbHelper.saveSyncQueue(snapshot);
      } catch (e) {
        debugPrint('Erro ao salvar fila de sync no SQLite: $e');
      }
    });
  }

  void _enqueueOperation(String type, String month, Map<String, dynamic> payload) {
    final bool canEventuallySync = _activeUserEmail != null && !isActiveUserOffline;
    if (!isSyncEnabled && !canEventuallySync) {
      // Se a conta atual for offline/convidado, não enfileira para o Google Sheets
      return;
    }
    if (type == 'delete_month') {
      // Deleções de mês na nuvem são executadas diretamente e não bloqueiam a fila offline
      return;
    }

    if (type == 'sync_items') {
      // Remove apenas operações pendentes que NÃO estão em execução no momento,
      // evitando corromper o índice 0 enquanto processSyncQueue aguarda a rede.
      _syncQueue.removeWhere(
        (op) => op.type == 'sync_items' && op.month == month && op.id != _inFlightSyncOpId,
      );
      _markMonthDirty(month);
    }

    final opId = '${DateTime.now().microsecondsSinceEpoch}_${++_syncOpSeq}';
    _syncQueue.add(SyncOperation(
      id: opId,
      type: type,
      month: month,
      payload: payload,
    ));
    _saveSyncQueue();
    _safeNotify();
    
    if (isSyncEnabled && !_isProcessingQueue) {
      processSyncQueue();
    }
  }

  Future<void> processSyncQueue() async {
    if (!isSyncEnabled) {
      debugPrint('Sincronização em nuvem desativada para a conta atual. Fila de sync pausada.');
      return;
    }
    if (_isProcessingQueue) return;
    _isProcessingQueue = true;
    _safeNotify();

    try {
      while (_syncQueue.isNotEmpty) {
        final op = _syncQueue.first;
        _inFlightSyncOpId = op.id;
        debugPrint('Processando operação de sync offline: ${op.type} para o mês ${op.month}');
        
        // Se a operação for delete_month, descarta imediatamente
        if (op.type == 'delete_month') {
          debugPrint('🧹 Descartando delete_month da fila: ${op.month}');
          _syncQueue.removeWhere((queued) => queued.id == op.id);
          await _saveSyncQueue();
          _safeNotify();
          continue;
        }

        final allLocalMonths = await _dbHelper.getMonthsList();
        bool isMonthMissingLocally = !allLocalMonths.contains(op.month);
        if (op.type == 'rename_month') {
          final newTitle = op.payload['newTitle'] as String?;
          if (newTitle != null && allLocalMonths.contains(newTitle)) {
            isMonthMissingLocally = false;
          }
        }

        // Se o mês foi excluído localmente, descarta imediatamente qualquer operação pendente
        if (isMonthMissingLocally) {
          debugPrint('🧹 Descartando operação de sync para mês inexistente localmente: ${op.type} (${op.month})');
          _syncQueue.removeWhere((queued) => queued.id == op.id);
          await _saveSyncQueue();
          _safeNotify();
          continue;
        }
        
        try {
          if (op.type == 'sync_items') {
            await _dbWriteChain;
            final int mutationVersionAtStart = _localMutationVersion[op.month] ?? 0;
            final List<Item> items = List<Item>.from(
              _itemsCache[op.month] ?? await _dbHelper.getItems(op.month),
            );
            await _service.overwriteAllItems(op.month, items);
            final bool hasConcurrentEdit =
                (_localMutationVersion[op.month] ?? 0) != mutationVersionAtStart ||
                _syncQueue.any((queued) =>
                    queued.id != op.id && queued.type == 'sync_items' && queued.month == op.month);
            if (!hasConcurrentEdit) {
              _clearMonthDirty(op.month);
            }
          } else if (op.type == 'update_budget') {
            final double budgetValue = (op.payload['budget'] as num).toDouble();
            await _service.updateBudget(budgetValue, title: op.month);
          } else if (op.type == 'create_month') {
            final title = op.payload['title'] as String;
            final useTemplate = op.payload['useTemplate'] as bool;
            final initialBudget = op.payload['initialBudget'] != null ? (op.payload['initialBudget'] as num).toDouble() : null;
            final sourceMonth = op.payload['sourceMonth'] as String?;
            final resetPrices = op.payload['resetPrices'] as bool? ?? true;
            final resetQuantities = op.payload['resetQuantities'] as bool? ?? false;
            await _service.createNewMonth(
              title,
              useTemplate,
              initialBudget: initialBudget,
              sourceMonth: sourceMonth,
              resetPrices: resetPrices,
              resetQuantities: resetQuantities,
              updateCurrentTitle: false,
            );
            // Garante que itens já preenchidos localmente para esta lista subam para a aba recém-criada
            final bool hasQueuedSync = _syncQueue.any(
              (queued) => queued.type == 'sync_items' && queued.month == title,
            );
            if (!hasQueuedSync) {
              await _dbWriteChain;
              final localItems = List<Item>.from(
                _itemsCache[title] ?? await _dbHelper.getItems(title),
              );
              if (localItems.isNotEmpty) {
                final int ver = _localMutationVersion[title] ?? 0;
                await _service.overwriteAllItems(title, localItems);
                if ((_localMutationVersion[title] ?? 0) == ver) {
                  _clearMonthDirty(title);
                }
              }
            }
          } else if (op.type == 'rename_month') {
            final oldTitle = op.payload['oldTitle'] as String;
            final newTitle = op.payload['newTitle'] as String;
            await _service.renameMonth(oldTitle, newTitle);
          } else if (op.type == 'finalize_month') {
            final isFinalized = op.payload['isFinalized'] as bool;
            final summary = await _service.getSummaryOnly(op.month);
            await _service.updateSummary(
              op.month,
              summary['total'] ?? 0.0,
              summary['balance'] ?? 0.0,
              totalItems: (summary['totalItems'] ?? 0.0).toInt(),
              boughtItems: (summary['boughtItems'] ?? 0.0).toInt(),
              isFinalized: isFinalized,
            );
          }

          // Remove EXATAMENTE a operação concluída (por ID), preservando novas operações concorrentes
          _syncQueue.removeWhere((queued) => queued.id == op.id);
          await _saveSyncQueue();
          _safeNotify();
        } catch (e) {
          final errStr = e.toString();
          final cleanErr = (errStr.contains('<!DOCTYPE html>') || errStr.toLowerCase().contains('<html'))
              ? 'FormatException: Resposta HTML inválida do Sheets API (portal captivo ou erro do servidor)'
              : errStr;

          // Nunca descarta silenciosamente sync_items/create_month/update_budget em caso de erro;
          // preserva a fila e o estado local sujo para reintentar quando a nuvem responder.
          debugPrint('Erro ao processar sync offline (${op.type} - ${op.month}): $cleanErr. Pausando fila.');
          _lastSyncError = cleanErr;
          break;
        }
      }
      if (_syncQueue.isEmpty) {
        _lastSyncError = null;
      }
    } finally {
      _inFlightSyncOpId = null;
      _isProcessingQueue = false;
      _safeNotify();
    }
  }
  final UserSheetsService _service = UserSheetsService();

  Future<String?> getActiveSpreadsheetId() => _service.getActiveSpreadsheetId();
  Future<String?> getActiveSpreadsheetUrl() => _service.getActiveSpreadsheetUrl();
  Future<bool> shareSpreadsheetWithEmail(String email, {bool asWriter = true}) =>
      _service.shareSpreadsheetWithEmail(email, asWriter: asWriter);
  Future<String?> makeSpreadsheetPublicWithLink() => _service.makeSpreadsheetPublicWithLink();
  Future<bool> isUsingCustomSharedSpreadsheet() => _service.isUsingCustomSharedSpreadsheet();
  Future<void> restoreDefaultSpreadsheet() async {
    await resetToDefaultSpreadsheet();
  }
  Future<void> connectToSharedSpreadsheet(String rawUrlOrId) async {
    await setCustomSpreadsheet(rawUrlOrId);
  }
  final NotificationService _notificationService = NotificationService();
  
  /// Local memory cache for items indexed by month title.
  final Map<String, List<Item>> _itemsCache = {};

  /// List of items for the currently active month.
  List<Item> _items = [];
  
  /// List of all available month titles (worksheets).
  List<String> _months = [];
  
  /// Loading state for items list (only true when there is NO local data at all).
  bool _isLoading = false;

  /// Whether a background cloud sync is running (non-blocking, no UI overlay).
  bool _isSyncingBackground = false;
  
  /// Loading state for months list.
  bool _isMonthsLoading = false;
  
  /// Local cache for financial summaries (budget, total, etc.) indexed by month title.
  final Map<String, Map<String, double>> _cachedSummary = {};
  
  /// Comprehensive price history for all items encountered across all lists.
  Map<String, List<Map<String, dynamic>>> _priceHistoryCache = {};
  
  bool _isPreFetchingStats = false;
  bool _isSyncingSummaries = false;
  DateTime? _lastDashboardUpdate;
  DateTime? _lastSummarySync;
  DateTime? _lastPriceHistoryCloudSync;
  final Map<String, DateTime> _lastItemsSync = {};

  /// Reverse index from barcode to history entries for O(1) instant barcode lookup
  final Map<String, List<Map<String, dynamic>>> _barcodeToHistoryCache = {};
  final Map<String, String> _nameToBarcodeCache = {};
  final Map<String, String> _barcodeCatalogCache = {};
  final Map<String, int> _localMutationVersion = {};
  final Map<String, Set<String>> _deletedItemKeysCache = {};
  final Set<String> _dirtyMonths = {};
  Future<void> _dbWriteChain = Future.value();
  Timer? _backupSnapshotTimer;
  bool _hasPendingPriceHistorySave = false;

  /// Fast memoization cache for item price badges
  final Map<String, Map<String, dynamic>> _badgeInfoCache = {};

  /// Cache for month comparable integer keys
  static final Map<String, int> _monthComparableCache = {};

  /// Debounce timer for saving price history to SharedPreferences
  Timer? _savePriceHistoryTimer;
  
  /// List of user-defined essential items for quick import.
  List<String> _essentialItems = [];

  List<Item> get items => _items;
  List<String> get months => _months;

  @visibleForTesting
  void setMonthsForTesting(List<String> testMonths) {
    _months = List.from(testMonths);
  }

  @visibleForTesting
  void setItemsForTesting(List<Item> testItems, {String? month}) {
    final target = month ?? currentMonth;
    if (month != null) {
      _service.setCurrentTitle(month);
    }
    _items = [
      for (int i = 0; i < testItems.length; i++)
        testItems[i].index != null ? testItems[i] : testItems[i].copyWith(index: i + 7),
    ];
    _itemsCache[target] = List<Item>.from(_items);
    _rememberBarcodesFromList(_items);
  }

  Future<T> _enqueueDbWrite<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _dbWriteChain = _dbWriteChain.then((_) async {
      try {
        final result = await action();
        if (!completer.isCompleted) completer.complete(result);
      } catch (e, st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  void _scheduleLocalBackupSnapshot() {
    _backupSnapshotTimer?.cancel();
    _backupSnapshotTimer = Timer(const Duration(milliseconds: 400), () {
      _enqueueDbWrite(() async {
        try {
          await _dbHelper.saveLocalBackupSnapshot();
        } catch (e) {
          debugPrint('Aviso ao salvar snapshot debounced: $e');
        }
      });
    });
  }

  Future<void> _persistItemsLocal(String month, List<Item> items, {String contextLabel = 'itens'}) async {
    final snapshot = List<Item>.from(items);
    await _enqueueDbWrite(() async {
      try {
        await _dbHelper.saveItems(month, snapshot);
      } catch (e) {
        debugPrint('Erro ao salvar $contextLabel no SQLite: $e');
      }
    });
    _scheduleLocalBackupSnapshot();
  }

  /// Força o flush imediato de todas as gravações locais pendentes (SQLite, fila de sync,
  /// histórico de preços, dirty flags e snapshot de backup) ao pausar/sair do app.
  Future<void> flushPendingPersistence() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_dirtyMonthsPrefsKey, _dirtyMonths.toList());
      if (_hasPendingPriceHistorySave) {
        _savePriceHistoryTimer?.cancel();
        _hasPendingPriceHistorySave = false;
        await prefs.setString(
          'cache_price_history_v2_$_userPrefsPrefix',
          jsonEncode(_priceHistoryCache),
        );
      }
    } catch (e) {
      debugPrint('Aviso ao fazer flush de preferências: $e');
    }

    _backupSnapshotTimer?.cancel();
    _backupSnapshotTimer = null;

    final queueSnapshot = List<SyncOperation>.from(_syncQueue);
    await _enqueueDbWrite(() async {
      try {
        await _dbHelper.saveSyncQueue(queueSnapshot);
      } catch (_) {}
      try {
        await _dbHelper.saveLocalBackupSnapshot();
      } catch (_) {}
    });
  }

  void _bumpLocalMutation(String month) {
    _localMutationVersion[month] = (_localMutationVersion[month] ?? 0) + 1;
    _markMonthDirty(month);
  }

  String get _dirtyMonthsPrefsKey => 'dirty_sync_months_$_userPrefsPrefix';

  Future<void> _loadDirtyMonths() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(_dirtyMonthsPrefsKey) ?? const <String>[];
      _dirtyMonths
        ..clear()
        ..addAll(list.map((e) => e.trim()).where((e) => e.isNotEmpty));
    } catch (_) {}
  }

  void _markMonthDirty(String month) {
    final clean = month.trim();
    if (clean.isEmpty) return;
    if (_dirtyMonths.add(clean)) {
      SharedPreferences.getInstance().then((prefs) {
        prefs.setStringList(_dirtyMonthsPrefsKey, _dirtyMonths.toList());
      }).catchError((_) {});
    }
  }

  void _clearMonthDirty(String month) {
    final clean = month.trim();
    if (_dirtyMonths.remove(clean)) {
      SharedPreferences.getInstance().then((prefs) {
        prefs.setStringList(_dirtyMonthsPrefsKey, _dirtyMonths.toList());
      }).catchError((_) {});
    }
  }

  Future<void> _loadBarcodeCatalog() async {
    try {
      final catalog = await _dbHelper.getBarcodeCatalog();
      if (catalog.isNotEmpty) {
        _barcodeCatalogCache.addAll(catalog);
        for (final entry in catalog.entries) {
          _nameToBarcodeCache[entry.key] = entry.value;
        }
      }
    } catch (e) {
      debugPrint('Erro ao carregar catálogo de códigos de barra: $e');
    }
  }

  void _rememberBarcode(String name, String? barcode) {
    final cleanBc = Item.parseBarcode(barcode);
    final norm = Utils.normalize(name);
    if (norm.isEmpty || cleanBc == null || cleanBc.isEmpty) return;
    _nameToBarcodeCache[norm] = cleanBc;
    _barcodeCatalogCache[norm] = cleanBc;
    _dbHelper.saveBarcodeCatalogEntry(norm, cleanBc).catchError((_) {});
  }

  void _rememberBarcodesFromList(List<Item> list) {
    final Map<String, String> batch = {};
    for (final it in list) {
      final bc = Item.parseBarcode(it.barcode);
      final norm = Utils.normalize(it.name);
      if (norm.isNotEmpty && bc != null && bc.isNotEmpty) {
        _nameToBarcodeCache[norm] = bc;
        _barcodeCatalogCache[norm] = bc;
        batch[norm] = bc;
      }
    }
    if (batch.isNotEmpty) {
      _dbHelper.saveBarcodeCatalogBatch(batch).catchError((_) {});
    }
  }

  Set<String> _computeMissingTombstoneKeys(List<Item> removedItems) {
    final remainingNames = _items.map((it) => Utils.normalize(it.name)).toSet();
    final remainingBarcodes = _items
        .map((it) => Item.parseBarcode(it.barcode))
        .whereType<String>()
        .toSet();

    final keys = <String>{};
    for (final it in removedItems) {
      final norm = Utils.normalize(it.name);
      if (norm.isNotEmpty && !remainingNames.contains(norm)) {
        keys.add(norm);
      }
      final bc = Item.parseBarcode(it.barcode);
      if (bc != null && bc.isNotEmpty && !remainingBarcodes.contains(bc)) {
        keys.add('bc:$bc');
      }
    }
    return keys;
  }

  Future<Set<String>> _getDeletedItemKeys(String month) async {
    final cleanMonth = month.trim().toLowerCase();
    final memSet = _deletedItemKeysCache.putIfAbsent(cleanMonth, () => <String>{});
    try {
      final dbKeys = await _dbHelper.getDeletedItemKeys(month);
      memSet.addAll(dbKeys);
    } catch (_) {}
    return Set<String>.from(memSet);
  }

  Future<void> _markItemsDeleted(String month, List<Item> removedItems) async {
    final keys = _computeMissingTombstoneKeys(removedItems);
    if (keys.isEmpty) return;
    final cleanMonth = month.trim().toLowerCase();
    _deletedItemKeysCache.putIfAbsent(cleanMonth, () => <String>{}).addAll(keys);
    try {
      await _dbHelper.markItemsDeleted(month, keys);
    } catch (_) {}
  }

  Future<void> _clearDeletedItems(String month, List<Item> activeItems) async {
    if (activeItems.isEmpty) return;
    final keys = <String>{};
    for (final it in activeItems) {
      final norm = Utils.normalize(it.name);
      if (norm.isNotEmpty) keys.add(norm);
      final bc = Item.parseBarcode(it.barcode);
      if (bc != null && bc.isNotEmpty) keys.add('bc:$bc');
    }
    if (keys.isEmpty) return;
    final cleanMonth = month.trim().toLowerCase();
    _deletedItemKeysCache[cleanMonth]?.removeAll(keys);
    try {
      await _dbHelper.clearDeletedItems(month, keys);
    } catch (_) {}
  }

  void _prunePriceHistoryForDeletedItems(String month, List<Item> removedItems) {
    final remainingNames = _items.map((it) => Utils.normalize(it.name)).toSet();
    final monthLower = month.trim().toLowerCase();
    bool changed = false;

    for (final it in removedItems) {
      final norm = Utils.normalize(it.name);
      if (norm.isEmpty || remainingNames.contains(norm)) continue;
      final list = _priceHistoryCache[norm];
      if (list != null) {
        final origLen = list.length;
        list.removeWhere((e) => (e['month'] as String? ?? '').trim().toLowerCase() == monthLower);
        if (list.length != origLen) {
          changed = true;
          if (list.isEmpty) {
            _priceHistoryCache.remove(norm);
          }
        }
      }
      _invalidateBadgeCacheForItem(it.name);
    }

    if (changed) {
      _scheduleSavePriceHistory();
    }
  }

  /// Retorna as listas de carrinhos na ordem de criação decrescente (mais recentes criadas no topo).
  List<String> get sortedMonthsDescending => _months.reversed.toList();

  /// Retorna as listas de carrinhos na ordem de criação crescente (mais antigas criadas no topo).
  List<String> get sortedMonthsAscending => List<String>.from(_months);
  bool get isLoading => _isLoading;
  bool get isSyncingBackground => _isSyncingBackground;
  bool get isMonthsLoading => _isMonthsLoading;
  bool get isSyncingSummaries => _isSyncingSummaries;
  Map<String, Map<String, double>> get cachedSummary => _cachedSummary;
  List<String> get essentialItems => _essentialItems;
  Map<String, List<Map<String, dynamic>>> get priceHistoryCache => _priceHistoryCache;

  bool isMonthFinalized(String month) => _cachedSummary[month]?['isFinalized'] == 1.0;
  bool get isCurrentMonthFinalized => isMonthFinalized(currentMonth);

  bool _hasExceededBudgetAlerted = false;

  /// Verifica se os gastos estouraram o orçamento e dispara o alerta apenas UMA vez.
  /// Novos itens adicionados posteriormente não disparam novos alertas repetidos.
  void _checkBudgetAlert(double newTotal, {bool force = false}) {
    final b = budget;
    if (b <= 0) return;

    final bool enabled = _animationSettings['enable_notifications'] ?? true;
    if (!enabled) return;

    final percent = newTotal / b;

    // Se o valor estiver abaixo do orçamento, reseta a flag para poder avisar novamente
    // caso o usuário remova itens e depois volte a ultrapassar o limite
    if (percent < 1.0) {
      _hasExceededBudgetAlerted = false;
      return;
    }

    // Só dispara se estourar o limite (>= 1.0) E se ainda NÃO tiver avisado neste ciclo
    if (percent >= 1.0 && (force || !_hasExceededBudgetAlerted)) {
      _hasExceededBudgetAlerted = true;
      final excedente = newTotal - b;
      final msg = excedente > 0
          ? 'Seus gastos (${Utils.formatCurrency(newTotal)}) ultrapassaram o orçamento de ${Utils.formatCurrency(b)} em ${Utils.formatCurrency(excedente)}.'
          : 'Seus gastos atingiram o limite do orçamento de ${Utils.formatCurrency(b)}.';
      _notificationService.showBudgetAlert('Limite Excedido!', msg);
    }
  }

  /// Updates local metrics and cache after a data change.
  void _updateLocalMetrics({Item? triggerItem, bool checkBudget = false}) async {
    final target = _service.currentMonthTitle;
    final total = totalCost;
    final b = budget;
    
    if (checkBudget && (triggerItem == null || triggerItem.quantity > 0)) {
      _checkBudgetAlert(total);
    }

    _updateNotification(); 

    final currentFinalized = _cachedSummary[target]?['isFinalized'] ?? 0.0;
    final newData = {
      'budget': b, 'total': total, 'balance': b - total,
      'totalItems': _items.fold(0.0, (s, it) => s + (it.isKg ? (it.quantity > 0 ? 1.0 : 0.0) : it.quantity)),
      'boughtItems': _items.where((it) => it.isBought).fold(0.0, (s, it) => s + (it.isKg ? (it.quantity > 0 ? 1.0 : 0.0) : it.quantity)),
      'isFinalized': currentFinalized,
    };

    if (target == realCurrentMonthName) _dashboardData = newData;
    _updateCacheForMonth(target, newData);
    QuickSummaryService.saveQuickSummary(
      month: target,
      totalSpent: total,
      budget: b,
      totalItems: _items.length,
      boughtItems: _items.where((it) => it.isBought).length,
    );
  }

  Map<String, dynamic>? findProductByBarcode(String barcode) {
    final cleanBarcode = Item.parseBarcode(barcode);
    if (cleanBarcode == null || cleanBarcode.isEmpty) return null;

    // 1. Procura na lista ativa
    for (var it in _items) {
      if (ReceiptItemMatcher.barcodesMatch(it.barcode, cleanBarcode)) {
        return {
          'name': it.name,
          'price': it.unitPrice,
          'category': it.category,
          'barcode': Item.parseBarcode(it.barcode) ?? cleanBarcode,
          'isKg': it.isKg,
        };
      }
    }

    // 2. Procura em todos os meses em cache (preserva o nome original)
    for (var monthItems in _itemsCache.values) {
      for (var it in monthItems) {
        if (ReceiptItemMatcher.barcodesMatch(it.barcode, cleanBarcode)) {
          return {
            'name': it.name,
            'price': it.unitPrice,
            'category': it.category,
            'barcode': Item.parseBarcode(it.barcode) ?? cleanBarcode,
            'isKg': it.isKg,
          };
        }
      }
    }

    // 3. Procura no cache de histórico de preços em O(1)
    if (_barcodeToHistoryCache.containsKey(cleanBarcode)) {
      final list = _barcodeToHistoryCache[cleanBarcode]!;
      if (list.isNotEmpty) {
        final entry = list.last;
        final String originalName = entry['name'] ?? '';
        return {
          'name': originalName, 
          'price': (entry['price'] as num?)?.toDouble() ?? 0.0,
          'category': entry['category'] ?? 'Outros',
          'barcode': cleanBarcode,
        };
      }
    }

    // 4. Procura no catálogo persistente de códigos de barras (sobrevive à limpeza/reinício)
    for (final entry in _barcodeCatalogCache.entries) {
      if (ReceiptItemMatcher.barcodesMatch(entry.value, cleanBarcode)) {
        final words = entry.key.split(' ').where((w) => w.isNotEmpty).map((w) {
          return w[0].toUpperCase() + w.substring(1);
        }).join(' ');
        if (words.isNotEmpty) {
          return {
            'name': words,
            'price': 0.0,
            'category': suggestCategoryForName(words),
            'barcode': cleanBarcode,
          };
        }
      }
    }
    return null;
  }

  String? findBarcodeForProductName(String name) {
    if (name.trim().isEmpty) return null;
    final normalized = Utils.normalize(name);

    if (_nameToBarcodeCache.containsKey(normalized)) {
      final cached = _nameToBarcodeCache[normalized]!;
      return cached.isNotEmpty ? cached : null;
    }

    // 1. Procura na lista ativa
    for (var it in _items) {
      final b = Item.parseBarcode(it.barcode);
      if (b != null && b.isNotEmpty) {
        final norm = Utils.normalize(it.name);
        _nameToBarcodeCache[norm] = b;
        if (norm == normalized) return b;
      }
    }

    // 2. Procura no catálogo persistente de códigos de barra
    final catalogBc = Item.parseBarcode(_barcodeCatalogCache[normalized]);
    if (catalogBc != null && catalogBc.isNotEmpty) {
      _nameToBarcodeCache[normalized] = catalogBc;
      return catalogBc;
    }

    // 3. Procura no histórico de preços
    if (_priceHistoryCache.containsKey(normalized)) {
      final history = _priceHistoryCache[normalized]!;
      for (var entry in history.reversed) {
        final b = Item.parseBarcode(entry['barcode']);
        if (b != null && b.isNotEmpty) {
          _nameToBarcodeCache[normalized] = b;
          return b;
        }
      }
    }

    // 4. Procura em todos os meses em cache
    for (var list in _itemsCache.values) {
      for (var it in list) {
        final b = Item.parseBarcode(it.barcode);
        if (b != null && b.isNotEmpty) {
          final norm = Utils.normalize(it.name);
          _nameToBarcodeCache[norm] = b;
          if (norm == normalized) return b;
        }
      }
    }

    // Marca sentinela como vazio para que próximas buscas sejam O(1)
    _nameToBarcodeCache[normalized] = '';
    return null;
  }

  void _fillMissingBarcodesInCurrentItems({bool notify = true}) {
    bool changed = false;
    for (int i = 0; i < _items.length; i++) {
      if (_items[i].barcode == null || _items[i].barcode!.trim().isEmpty) {
        final b = findBarcodeForProductName(_items[i].name);
        if (b != null && b.isNotEmpty) {
          _items[i] = _items[i].copyWith(barcode: b);
          changed = true;
        }
      }
    }
    if (changed) {
      final month = _service.currentMonthTitle;
      final snapshot = List<Item>.from(_items);
      _itemsCache[month] = snapshot;
      if (notify) _safeNotify();
      _persistItemsLocal(month, snapshot, contextLabel: 'códigos de barra preenchidos');
    }
  }

  Future<void> loadEssentialItems() async {
    final prefs = await SharedPreferences.getInstance();
    final key = 'essential_items_$_userPrefsPrefix';
    if (!prefs.containsKey(key)) {
      _essentialItems = List<String>.from(defaultEssentialItems);
      await prefs.setStringList(key, _essentialItems);
    } else {
      _essentialItems = prefs.getStringList(key) ?? [];
    }
    _safeNotify();
  }

  Future<void> resetEssentialItemsToDefault() async {
    final prefs = await SharedPreferences.getInstance();
    final key = 'essential_items_$_userPrefsPrefix';
    _essentialItems = List<String>.from(defaultEssentialItems);
    await prefs.setStringList(key, _essentialItems);
    _safeNotify();
  }

  Future<void> toggleEssentialItem(String name) async {
    if (_essentialItems.contains(name)) {
      _essentialItems.remove(name);
    } else {
      _essentialItems.add(name);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('essential_items_$_userPrefsPrefix', _essentialItems);
    _safeNotify();
  }

  Future<void> importEssentials() async {
    await initialization;
    if (_essentialItems.isEmpty) return;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) return;

    final existingNames = _items.map((it) => Utils.normalize(it.name)).toSet();
    final addedItems = <Item>[];
    int nextIndex = _items.isEmpty ? 7 : (_items.last.index ?? 6) + 1;

    for (var name in _essentialItems) {
      final norm = Utils.normalize(name);
      if (norm.isEmpty || existingNames.contains(norm)) continue;
      existingNames.add(norm);
      final effectiveBc = findBarcodeForProductName(name);
      final newItem = Item(
        index: nextIndex++,
        name: name,
        quantity: 0,
        unitPrice: 0,
        category: suggestCategoryForName(name),
        isBought: false,
        barcode: effectiveBc,
        supermarket: _selectedSupermarketFilter ?? _detectedSupermarket?['name'],
      );
      _items.add(newItem);
      addedItems.add(newItem);
    }

    if (addedItems.isEmpty) return;

    _bumpLocalMutation(month);
    _itemsCache[month] = List.from(_items);
    _rememberBarcodesFromList(addedItems);
    _updateLocalMetrics(checkBudget: false);
    _safeNotify();

    await _clearDeletedItems(month, addedItems);
    await _persistItemsLocal(month, _items, contextLabel: 'itens essenciais importados');
    _enqueueOperation('sync_items', month, {});
  }

  static const List<Map<String, dynamic>> barbecueTemplateItems = [
    {'name': 'Carvão Vegetal', 'category': 'Limpeza / Outros', 'isKg': false},
    {'name': 'Picanha / Fraldinha', 'category': 'Açougue', 'isKg': true},
    {'name': 'Linguiça Toscana', 'category': 'Açougue', 'isKg': true},
    {'name': 'Asa / Coração de Frango', 'category': 'Açougue', 'isKg': true},
    {'name': 'Pão de Alho', 'category': 'Padaria', 'isKg': false},
    {'name': 'Queijo Coalho', 'category': 'Laticínios', 'isKg': false},
    {'name': 'Cerveja', 'category': 'Bebidas', 'isKg': false},
    {'name': 'Refrigerante / Suco', 'category': 'Bebidas', 'isKg': false},
    {'name': 'Gelo', 'category': 'Bebidas', 'isKg': false},
    {'name': 'Sal Grosso', 'category': 'Mercearia', 'isKg': false},
    {'name': 'Farofa Pronta', 'category': 'Mercearia', 'isKg': false},
    {'name': 'Guardanapos / Descartáveis', 'category': 'Limpeza / Outros', 'isKg': false},
  ];

  Future<void> importTemplateItems(List<Map<String, dynamic>> templateList) async {
    await initialization;
    if (templateList.isEmpty) return;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) return;

    final existingNames = _items.map((it) => Utils.normalize(it.name)).toSet();
    final addedItems = <Item>[];
    int nextIndex = _items.isEmpty ? 7 : (_items.last.index ?? 6) + 1;

    for (var raw in templateList) {
      final name = raw['name'] as String;
      final norm = Utils.normalize(name);
      if (norm.isEmpty || existingNames.contains(norm)) continue;
      existingNames.add(norm);
      final category = (raw['category'] as String?) ?? 'Açougue';
      final isKg = (raw['isKg'] as bool?) ?? false;
      final effectiveBc = findBarcodeForProductName(name);
      final newItem = Item(
        index: nextIndex++,
        name: name,
        quantity: 1,
        unitPrice: 0,
        category: category,
        isKg: isKg,
        isBought: false,
        barcode: effectiveBc,
        supermarket: _selectedSupermarketFilter ?? _detectedSupermarket?['name'],
      );
      _items.add(newItem);
      addedItems.add(newItem);
    }

    if (addedItems.isEmpty) return;

    _bumpLocalMutation(month);
    _itemsCache[month] = List.from(_items);
    _rememberBarcodesFromList(addedItems);
    _updateLocalMetrics(checkBudget: false);
    _safeNotify();

    await _clearDeletedItems(month, addedItems);
    await _persistItemsLocal(month, _items, contextLabel: 'itens de modelo importados');
    _enqueueOperation('sync_items', month, {});
  }

  Future<void> importSharedItems(
    List<Item> sharedItems, {
    bool replaceExisting = false,
    String? listTitle,
    double? newBudget,
  }) async {
    if (listTitle != null && listTitle.trim().isNotEmpty && listTitle != currentMonth) {
      if (!_months.contains(listTitle)) {
        await createNewMonth(listTitle, false);
      }
      await switchMonth(listTitle);
    }

    if (replaceExisting && sharedItems.isNotEmpty) {
      await removeMultipleItems(List<Item>.from(_items));
    }

    if (newBudget != null && newBudget > 0) {
      await updateBudget(newBudget);
    }

    if (replaceExisting) {
      for (var it in sharedItems) {
        final effectiveBc = Item.parseBarcode(it.barcode) ?? findBarcodeForProductName(it.name);
        await addItem(effectiveBc != null ? it.copyWith(barcode: effectiveBc) : it);
      }
    } else if (sharedItems.isNotEmpty) {
      final matchRes = ReceiptItemMatcher.matchItems(
        receiptItems: sharedItems,
        cartItems: _items,
        barcodeNameResolver: (bc) => findProductByBarcode(bc)?['name'] as String?,
      );
      for (int i = 0; i < sharedItems.length; i++) {
        final it = sharedItems[i];
        final incomingBc = Item.parseBarcode(it.barcode) ?? findBarcodeForProductName(it.name);
        final cartPos = matchRes.receiptToCartIndex[i];
        if (cartPos != null && cartPos >= 0 && cartPos < _items.length) {
          final existing = _items[cartPos];
          final existingBc = Item.parseBarcode(existing.barcode);
          if ((existingBc == null || existingBc.isEmpty) &&
              incomingBc != null &&
              incomingBc.isNotEmpty) {
            await updateItem(existing.copyWith(barcode: incomingBc));
          }
          continue;
        }
        await addItem(incomingBc != null ? it.copyWith(barcode: incomingBc) : it);
      }
    }
    _safeNotify();
  }

  /// Retorna os itens em cache para um determinado mês/lista sem alterar o mês ativo
  List<Item>? getCachedItemsForMonth(String month) {
    if (month == currentMonth) return List.from(_items);
    if (_itemsCache.containsKey(month)) return List.from(_itemsCache[month]!);
    return null;
  }

  /// Busca os itens de um mês/lista específico de forma assíncrona (cache ou banco local)
  Future<List<Item>> getItemsForMonth(String month) async {
    if (month == currentMonth) return List.from(_items);
    if (_itemsCache.containsKey(month) && _itemsCache[month]!.isNotEmpty) {
      return List.from(_itemsCache[month]!);
    }
    try {
      final dbItems = await _dbHelper.getItems(month);
      if (dbItems.isNotEmpty) {
        _itemsCache[month] = dbItems;
        return List.from(dbItems);
      }
    } catch (_) {}
    return [];
  }

  /// Obtém ou cria uma planilha compartilhada exclusiva para uma lista específica
  Future<String?> getOrCreateDedicatedSpreadsheetForList(String listTitle) async {
    try {
      final items = await getItemsForMonth(listTitle);
      final listBudget = (listTitle == currentMonth) ? budget : 0.0;
      return await _service.createOrGetDedicatedSpreadsheetForList(listTitle, items, budget: listBudget);
    } catch (e) {
      debugPrint('Erro ao criar planilha dedicada para $listTitle: $e');
      return null;
    }
  }

  /// Retorna o ID da planilha dedicada da lista se existir
  Future<String?> getDedicatedSpreadsheetIdForList(String listTitle) =>
      _service.getSpreadsheetIdForMonth(listTitle);

  String _normalizeKey(String title) => title.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '_');

  final Map<String, String?> _syncIdByMonth = {};
  String? _activeListeningSyncId;

  /// Indica se a lista atualmente aberta possui sincronização compartilhada em tempo real ativa
  bool get hasActiveSharedSync => _activeListeningSyncId != null && _activeListeningSyncId!.isNotEmpty;

  /// Obtém o syncId persistido para um determinado mês/lista
  Future<String?> getSyncIdForMonth(String month) async {
    if (_syncIdByMonth.containsKey(month)) return _syncIdByMonth[month];
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = 'shared_sync_id_for_${_normalizeKey(month)}';
      final val = prefs.getString(key);
      _syncIdByMonth[month] = val;
      return val;
    } catch (_) {
      return null;
    }
  }

  /// Salva ou remove o syncId associado a uma lista
  Future<void> setSyncIdForMonth(String month, String? syncId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = 'shared_sync_id_for_${_normalizeKey(month)}';
      if (syncId == null || syncId.trim().isEmpty) {
        await prefs.remove(key);
        _syncIdByMonth[month] = null;
      } else {
        await prefs.setString(key, syncId.trim());
        _syncIdByMonth[month] = syncId.trim();
      }
    } catch (_) {}
  }

  /// Retorna o syncId existente ou gera um novo e persiste
  Future<String> getOrCreateSyncIdForMonth(String month) async {
    final existing = await getSyncIdForMonth(month);
    if (existing != null && existing.isNotEmpty) return existing;
    final newId = 'c_${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';
    await setSyncIdForMonth(month, newId);
    return newId;
  }

  /// Inicia a escuta ativa de atualizações remotas para a lista informada
  Future<void> startSyncListeningForMonth(String month) async {
    final sid = await getSyncIdForMonth(month);
    if (sid != null && sid.isNotEmpty) {
      _activeListeningSyncId = sid;
      SharedListSyncService.instance.startListening(
        syncId: sid,
        onRemoteUpdate: (event) => _applyRemoteSyncEvent(event, month),
      );
    } else {
      _activeListeningSyncId = null;
      SharedListSyncService.instance.stopListening();
    }
    _safeNotify();
  }

  /// Aplica evento remoto recebido de outro aparelho na lista aberta
  Future<void> _applyRemoteSyncEvent(Map<String, dynamic> event, String month) async {
    if (currentMonth != month) return;

    final act = event['act'] as String?;
    final d = event['d'];
    if (act == null || d is! Map<String, dynamic>) return;

    bool changed = false;

    if (act == 'toggle') {
      final name = d['name'] as String?;
      final barcode = d['barcode'] as String?;
      final isBought = d['isBought'] == true;

      for (var it in _items) {
        bool match = false;
        if (barcode != null && barcode.isNotEmpty && it.barcode != null && it.barcode!.isNotEmpty) {
          match = Item.parseBarcode(it.barcode) == Item.parseBarcode(barcode);
        }
        if (!match && name != null && name.isNotEmpty) {
          match = Utils.normalize(it.name) == Utils.normalize(name);
        }
        if (match) {
          if (it.isBought != isBought) {
            it.isBought = isBought;
            changed = true;
          }
          break;
        }
      }
    } else if (act == 'update') {
      final name = d['name'] as String?;
      final barcode = d['barcode'] as String?;

      for (var it in _items) {
        bool match = false;
        if (barcode != null && barcode.isNotEmpty && it.barcode != null && it.barcode!.isNotEmpty) {
          match = Item.parseBarcode(it.barcode) == Item.parseBarcode(barcode);
        }
        if (!match && name != null && name.isNotEmpty) {
          match = Utils.normalize(it.name) == Utils.normalize(name);
        }
        if (match) {
          if (d.containsKey('quantity')) it.quantity = (d['quantity'] as num).toDouble();
          if (d.containsKey('unitPrice')) it.unitPrice = (d['unitPrice'] as num).toDouble();
          if (d.containsKey('isBought')) it.isBought = d['isBought'] == true;
          if (d.containsKey('category') && (d['category'] as String).isNotEmpty) it.category = d['category'] as String;
          if (d.containsKey('isKg')) it.isKg = d['isKg'] == true;
          changed = true;
          break;
        }
      }
    } else if (act == 'add') {
      final name = d['name'] as String? ?? 'Item';
      final barcode = d['barcode'] as String?;

      bool alreadyExists = _items.any((it) {
        if (barcode != null && barcode.isNotEmpty && it.barcode != null && it.barcode!.isNotEmpty) {
          return Item.parseBarcode(it.barcode) == Item.parseBarcode(barcode);
        }
        return Utils.normalize(it.name) == Utils.normalize(name);
      });

      if (!alreadyExists) {
        final nextIndex = _items.isEmpty ? 7 : (_items.last.index ?? 6) + 1;
        final newItem = Item(
          index: nextIndex,
          name: name,
          quantity: (d['quantity'] as num?)?.toDouble() ?? 1.0,
          unitPrice: (d['unitPrice'] as num?)?.toDouble() ?? 0.0,
          category: (d['category'] as String?) ?? 'Outros',
          isKg: d['isKg'] == true,
          isBought: d['isBought'] == true,
          barcode: barcode,
        );
        _items.add(newItem);
        _rememberBarcode(newItem.name, newItem.barcode);
        await _clearDeletedItems(month, [newItem]);
        changed = true;
      }
    } else if (act == 'remove') {
      final name = d['name'] as String?;
      final barcode = d['barcode'] as String?;
      final removedList = <Item>[];
      _items.removeWhere((it) {
        bool match = false;
        if (barcode != null && barcode.isNotEmpty && it.barcode != null && it.barcode!.isNotEmpty) {
          match = Item.parseBarcode(it.barcode) == Item.parseBarcode(barcode);
        } else if (name != null && name.isNotEmpty) {
          match = Utils.normalize(it.name) == Utils.normalize(name);
        }
        if (match) {
          removedList.add(it);
        }
        return match;
      });
      if (removedList.isNotEmpty) {
        await _markItemsDeleted(month, removedList);
        _prunePriceHistoryForDeletedItems(month, removedList);
        changed = true;
      }
    }

    if (changed) {
      _bumpLocalMutation(month);
      _itemsCache[month] = List.from(_items);
      _updateLocalMetrics(checkBudget: false);
      _safeNotify();
      await _persistItemsLocal(month, _items, contextLabel: 'sincronização remota');
    }
  }

  /// Importa a lista compartilhada associando à planilha dedicada ou canal de sync
  Future<void> importSharedListWithSpreadsheet({
    required String title,
    required String? spreadsheetId,
    required List<Item> fallbackItems,
    double? budget,
    String? syncId,
  }) async {
    // 1. Cria a lista no app do outro usuário se ainda não existir
    if (!_months.contains(title)) {
      await createNewMonth(title, false, initialBudget: budget);
    } else if (budget != null && budget > 0) {
      await updateBudget(budget);
    }

    // 2. Se houver planilha compartilhada para esta lista, associa o ID exclusivamente a ela
    if (spreadsheetId != null && spreadsheetId.isNotEmpty) {
      await _service.setSpreadsheetIdForMonth(title, spreadsheetId);
    }

    // 3. Se houver syncId para sincronização peer-to-peer em tempo real
    if (syncId != null && syncId.isNotEmpty) {
      await setSyncIdForMonth(title, syncId);
    }

    // 4. Alterna para esta lista
    await switchMonth(title);

    // 5. Mescla os itens recebidos com a lista local de forma 100% segura e não-destrutiva!
    // NUNCA apaga produtos locais existentes e nunca esvazia a lista se a compartilhada vier vazia!
    if (fallbackItems.isNotEmpty) {
      await importSharedItems(fallbackItems, replaceExisting: false, listTitle: title, newBudget: budget);
    }

    // 6. Ativa escuta em tempo real
    await startSyncListeningForMonth(title);

    // 7. Se houver planilha dedicada e sincronização Google ativa, sincroniza em background
    if (spreadsheetId != null && spreadsheetId.isNotEmpty && isSyncEnabled) {
      _runBackgroundSync(title);
    }
    _safeNotify();
  }

  /// Importa e abre diretamente a lista compartilhada recebida (Zero cliques adicionais)
  Future<void> importAndOpenSharedList(SharedListPayload payload) async {
    await importSharedListWithSpreadsheet(
      title: payload.title,
      spreadsheetId: payload.spreadsheetId,
      fallbackItems: payload.items,
      budget: payload.budget,
      syncId: payload.syncId,
    );
  }

  double get totalCost => _items.where((it) => it.isBought).fold(0.0, (sum, item) => sum + item.totalPrice);
  
  double get budget {
    final current = _service.currentMonthTitle;
    return _cachedSummary[current]?['budget'] ?? _service.budget;
  }
  
  double get totalFromSheet {
    final current = _service.currentMonthTitle;
    if (_items.isNotEmpty) return totalCost;
    return _cachedSummary[current]?['total'] ?? _service.totalFromSheet;
  }

  String get currentMonth => _service.currentMonthTitle;

  String? findVigentMonth(List<String> monthsList) {
    if (monthsList.isEmpty) return null;
    final now = DateTime.now();
    final monthsPt = [
      'Janeiro', 'Fevereiro', 'Março', 'Abril', 'Maio', 'Junho',
      'Julho', 'Agosto', 'Setembro', 'Outubro', 'Novembro', 'Dezembro'
    ];
    final monthName = monthsPt[now.month - 1].toLowerCase();
    final monthAbbr = monthName.substring(0, 3);
    final yearFull = now.year.toString();
    final yearShort = yearFull.substring(2);
    final monthNum = now.month.toString().padLeft(2, '0');
    final monthNumShort = now.month.toString();
    
    final List<String> matches = [];
    for (var m in monthsList) {
      final norm = m.toLowerCase();
      bool isMatch = false;
      if (norm.contains(monthName) && (norm.contains(yearFull) || norm.contains(yearShort))) {
        isMatch = true;
      } else if (norm.contains(monthAbbr) && (norm.contains(yearFull) || norm.contains(yearShort))) {
        isMatch = true;
      } else if ((norm.contains('$monthNum/$yearFull') || norm.contains('$monthNum/$yearShort') ||
           norm.contains('$monthNum-$yearFull') || norm.contains('$monthNum-$yearShort') ||
           norm.contains('$monthNum $yearFull') || norm.contains('$monthNum $yearShort') ||
           norm.contains('$monthNum.$yearFull') || norm.contains('$monthNum.$yearShort') ||
           norm.contains('${monthNum}_$yearFull') || norm.contains('${monthNum}_$yearShort') ||
           norm.contains('$monthNum$yearFull') || norm.contains('$monthNum$yearShort'))) {
        isMatch = true;
      } else if ((norm.contains('$monthNumShort/$yearFull') || norm.contains('$monthNumShort/$yearShort') ||
           norm.contains('$monthNumShort-$yearFull') || norm.contains('$monthNumShort-$yearShort') ||
           norm.contains('$monthNumShort $yearFull') || norm.contains('$monthNumShort $yearShort') ||
           norm.contains('$monthNumShort.$yearFull') || norm.contains('$monthNumShort.$yearShort'))) {
        isMatch = true;
      } else if (norm == monthName || norm == monthAbbr) {
        isMatch = true;
      }
      
      if (isMatch) {
        matches.add(m);
      }
    }
    
    if (matches.isEmpty) return null;
    if (matches.length == 1) return matches.first;
    
    // If multiple matches, prioritize the one that has items in summaries
    for (var m in matches) {
      final summary = _cachedSummary[m];
      if (summary != null && (summary['totalItems'] ?? 0.0) > 0) {
        return m;
      }
    }
    
    // Otherwise, prefer current month if it's in matches
    if (matches.contains(currentMonth)) {
      return currentMonth;
    }
    
    return matches.first;
  }

  String get realCurrentMonthName {
    // 1. Prioriza encontrar o mês vigente do calendário atual (ex: Outubro 2026)
    final matched = findVigentMonth(_months);
    if (matched != null) return matched;
    
    // 2. Se não houver correspondente exato ao calendário, usa o último mês criado (mais recente)
    if (_months.isNotEmpty) {
      return _months.last;
    }
    
    // 3. Se o mês ativo for válido e estiver na lista, usa ele
    if (currentMonth.isNotEmpty && _months.contains(currentMonth)) {
      return currentMonth;
    }
    
    // 4. Fallback final para o mês corrente do calendário
    final now = DateTime.now();
    final monthsPt = [
      'Janeiro', 'Fevereiro', 'Março', 'Abril', 'Maio', 'Junho',
      'Julho', 'Agosto', 'Setembro', 'Outubro', 'Novembro', 'Dezembro'
    ];
    return '${monthsPt[now.month - 1]} ${now.year}';
  }

  Map<String, double> _dashboardData = {'budget': 0.0, 'total': 0.0, 'balance': 0.0, 'totalItems': 0.0, 'boughtItems': 0.0};
  Map<String, double> get dashboardData => _dashboardData;

  Future<void> _loadDashboardData({bool force = false}) async {
    final currentName = realCurrentMonthName;
    
    // Se o mês atual não existir na lista de carrinhos ativos, zera o painel e não sincroniza
    final bool hasMonth = _months.contains(currentName);
    if (!hasMonth) {
      _dashboardData = {
        'budget': 0.0,
        'total': 0.0,
        'balance': 0.0,
        'totalItems': 0.0,
        'boughtItems': 0.0,
      };
      _safeNotify();
      if (force || _lastSummarySync == null || DateTime.now().difference(_lastSummarySync!).inMinutes >= 5) {
        _getAllMonthsSummary(force: force);
      }
      return;
    }
    
    try {
      final summaries = await _dbHelper.getMonthsSummaries();
      if (summaries.containsKey(currentName)) {
        _dashboardData = summaries[currentName]!;
        _safeNotify();
      }
    } catch (e) {
      debugPrint('Erro ao ler dashboard do SQLite: $e');
    }

    if (!force && _lastDashboardUpdate != null && 
        DateTime.now().difference(_lastDashboardUpdate!).inMinutes < 5) {
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    await _syncDashboardCloud(currentName, prefs);
    _getAllMonthsSummary(force: force);
  }

  Future<void> loadDashboardData({bool force = false}) async {
    await initialization;
    await _loadDashboardData(force: force);
  }


  Future<void> _syncDashboardCloud(String target, SharedPreferences prefs) async {
    if (!isSyncEnabled) return;
    if (!_isSyncQueueLoaded) {
      await loadSyncQueue();
    }

    if (_syncQueue.any((op) => op.month == target) || _dirtyMonths.contains(target)) {
      debugPrint('Sync de dashboard evitado para o mês $target: existem operações ou alterações locais pendentes.');
      return;
    }

    // Se o mês não existe em _months, aborta a sincronização para evitar criar cache fantasma
    if (!_months.contains(target)) {
      debugPrint('Sync de dashboard abortado: o mês $target não existe em _months.');
      return;
    }

    try {
      final summary = await _service.getSummaryOnly(target);
      
      if (_syncQueue.any((op) => op.month == target) || _dirtyMonths.contains(target)) {
        debugPrint('Sync de dashboard descartado para o mês $target: nova operação pendente na fila.');
        return;
      }

      final existingLocal = _cachedSummary[target];
      final localItemCount = (existingLocal?['totalItems'] ?? 0.0);
      final cloudItemCount = (summary['totalItems'] ?? 0.0);
      if (localItemCount > 0 && cloudItemCount <= 0) {
        debugPrint('Sync de dashboard ignorado para $target: nuvem retornou 0 itens enquanto local possui $localItemCount.');
        return;
      }

      final newData = {
        'budget': summary['budget'] ?? 0.0, 
        'total': summary['total'] ?? 0.0,
        'balance': summary['balance'] ?? 0.0,
        'totalItems': summary['totalItems'] ?? 0.0,
        'boughtItems': summary['boughtItems'] ?? 0.0,
        'isFinalized': summary['isFinalized'] ?? _cachedSummary[target]?['isFinalized'] ?? 0.0,
      };

      if (target == realCurrentMonthName) {
        _dashboardData = newData;
        _lastDashboardUpdate = DateTime.now();
      }

      _updateCacheForMonth(target, newData);
      _lastSyncError = null;
      _safeNotify();
    } catch (e) {
      final errStr = e.toString();
      final cleanErr = (errStr.contains('<!DOCTYPE html>') || errStr.toLowerCase().contains('<html'))
          ? 'FormatException: Resposta HTML inválida do Sheets API (portal captivo ou erro do servidor)'
          : errStr;
      debugPrint('Erro Sync Dashboard: $cleanErr');
      _lastSyncError = cleanErr;
      _safeNotify();
    }
  }

  void _updateCacheForMonth(String month, Map<String, double> data) async {
    _cachedSummary[month] = data;
    try {
      await _dbHelper.updateMonthSummary(month, data);
    } catch (e) {
      debugPrint('Erro ao atualizar resumo do mês no SQLite: $e');
    }
  }

  static const List<String> categories = [
    'Hortifruti', 'Açougue e Frios', 'Padaria', 'Laticínios e Refrigerados',
    'Mercearia', 'Congelados e Prontos', 'Bebidas', 'Limpeza',
    'Higiene Pessoal', 'Utilidades', 'Outros'
  ];

  static const Map<String, String> categoryEmojis = {
    'Hortifruti': '🍎', 'Açougue e Frios': '🥩', 'Padaria': '🍞',
    'Laticínios e Refrigerados': '🥛', 'Mercearia': '🛒', 'Congelados e Prontos': '❄️',
    'Bebidas': '🥤', 'Limpeza': '🧼', 'Higiene Pessoal': '🪥', 'Utilidades': '🛠️', 'Outros': '📦',
  };

  static final Map<String, String> _smartCategories = {
    'arroz': 'Mercearia', 'feijao': 'Mercearia', 'feijão': 'Mercearia', 'macarrao': 'Mercearia', 'macarrão': 'Mercearia', 'oleo': 'Mercearia', 'óleo': 'Mercearia', 'sal': 'Mercearia', 'acucar': 'Mercearia', 'açúcar': 'Mercearia', 'cafe': 'Mercearia', 'café': 'Mercearia', 'farinha': 'Mercearia', 'extrato': 'Mercearia', 'molho': 'Mercearia', 'milho': 'Mercearia', 'azeite': 'Mercearia', 'biscoito': 'Mercearia', 'bolacha': 'Mercearia', 'atum': 'Mercearia', 'sardinha': 'Mercearia', 'maionese': 'Mercearia', 'ervilha': 'Mercearia',
    'banana': 'Hortifruti', 'maca': 'Hortifruti', 'maçã': 'Hortifruti', 'laranja': 'Hortifruti', 'limao': 'Hortifruti', 'limão': 'Hortifruti', 'tomate': 'Hortifruti', 'cebola': 'Hortifruti', 'alho': 'Hortifruti', 'batata': 'Hortifruti', 'cenoura': 'Hortifruti', 'alface': 'Hortifruti', 'couve': 'Hortifruti', 'repolho': 'Hortifruti', 'melancia': 'Hortifruti', 'mamao': 'Hortifruti', 'mamão': 'Hortifruti', 'uva': 'Hortifruti', 'pimentao': 'Hortifruti', 'pimentão': 'Hortifruti', 'cheiro verde': 'Hortifruti', 'coentro': 'Hortifruti',
    'carne': 'Açougue e Frios', 'frango': 'Açougue e Frios', 'peixe': 'Açougue e Frios', 'porco': 'Açougue e Frios', 'bife': 'Açougue e Frios', 'picanha': 'Açougue e Frios', 'alcatra': 'Açougue e Frios', 'coxao': 'Açougue e Frios', 'patinho': 'Açougue e Frios', 'file': 'Açougue e Frios', 'filé': 'Açougue e Frios', 'peito': 'Açougue e Frios', 'coxa': 'Açougue e Frios', 'asa': 'Açougue e Frios', 'linguica': 'Açougue e Frios', 'linguiça': 'Açougue e Frios', 'salsicha': 'Açougue e Frios', 'hamburguer': 'Açougue e Frios', 'hambúrguer': 'Açougue e Frios', 'bacon': 'Açougue e Frios', 'presunto': 'Açougue e Frios', 'mortadela': 'Açougue e Frios', 'salame': 'Açougue e Frios',
    'pao': 'Padaria', 'pão': 'Padaria', 'bolo': 'Padaria', 'torta': 'Padaria', 'salgado': 'Padaria', 'pao de queijo': 'Padaria', 'baguete': 'Padaria', 'bisnaga': 'Padaria', 'rosca': 'Padaria',
    'refrigerante': 'Bebidas', 'suco': 'Bebidas', 'agua': 'Bebidas', 'água': 'Bebidas', 'cerveja': 'Bebidas', 'vinho': 'Bebidas', 'vodka': 'Bebidas', 'energetico': 'Bebidas', 'energético': 'Bebidas', 'cha': 'Bebidas', 'chá': 'Bebidas', 'guarana': 'Bebidas', 'guaraná': 'Bebidas', 'coca': 'Bebidas',
    'sabao': 'Limpeza', 'sabão': 'Limpeza', 'detergente': 'Limpeza', 'amaciante': 'Limpeza', 'desinfetante': 'Limpeza', 'agua sanitaria': 'Limpeza', 'água sanitária': 'Limpeza', 'cloro': 'Limpeza', 'esponja': 'Limpeza', 'bucha': 'Limpeza', 'rodo': 'Limpeza', 'vassoura': 'Limpeza', 'pano': 'Limpeza', 'saco de lixo': 'Limpeza', 'inseticida': 'Limpeza', 'alcool': 'Limpeza', 'álcool': 'Limpeza',
    'papel higienico': 'Higiene Pessoal', 'papel higiênico': 'Higiene Pessoal', 'sabonete': 'Higiene Pessoal', 'shampoo': 'Higiene Pessoal', 'condicionador': 'Higiene Pessoal', 'creme dental': 'Higiene Pessoal', 'pasta de dente': 'Higiene Pessoal', 'escova': 'Higiene Pessoal', 'fio dental': 'Higiene Pessoal', 'desodorante': 'Higiene Pessoal', 'absorvente': 'Higiene Pessoal', 'laminas': 'Higiene Pessoal', 'barbeador': 'Higiene Pessoal', 'algodao': 'Higiene Pessoal', 'algodão': 'Higiene Pessoal', 'cotonete': 'Higiene Pessoal',
    'pizza': 'Congelados e Prontos', 'lasanha': 'Congelados e Prontos', 'nuggets': 'Congelados e Prontos', 'batata frita': 'Congelados e Prontos', 'sorvete': 'Congelados e Prontos', 'pao de queijo congelado': 'Congelados e Prontos', 'empadao': 'Congelados e Prontos',
    'leite': 'Laticínios e Refrigerados', 'queijo': 'Laticínios e Refrigerados', 'mussarela': 'Laticínios e Refrigerados', 'prato': 'Laticínios e Refrigerados', 'manteiga': 'Laticínios e Refrigerados', 'margarina': 'Laticínios e Refrigerados', 'iogurte': 'Laticínios e Refrigerados', 'requeijao': 'Laticínios e Refrigerados', 'requeijão': 'Laticínios e Refrigerados', 'creme de leite': 'Laticínios e Refrigerados', 'leite condensado': 'Laticínios e Refrigerados', 'danone': 'Laticínios e Refrigerados', 'yakult': 'Laticínios e Refrigerados',
    'pilha': 'Utilidades', 'lampada': 'Utilidades', 'lâmpada': 'Utilidades', 'fita': 'Utilidades', 'isopor': 'Utilidades', 'vela': 'Utilidades', 'fosforo': 'Utilidades', 'fósforo': 'Utilidades'
  };

  static String suggestCategoryForName(String name) {
    if (name.trim().isEmpty) return 'Outros';
    String normalized = Utils.normalize(name);
    for (var entry in _smartCategories.entries) {
      if (normalized.contains(entry.key)) return entry.value;
    }
    return 'Mercearia'; 
  }

  void _safeNotify() {
    if (!hasListeners) return;
    Future.microtask(notifyListeners);
  }

  Timer? _notificationDebounceTimer;
  void _updateNotification() {
    _notificationDebounceTimer?.cancel();
    _notificationDebounceTimer = Timer(const Duration(milliseconds: 300), () {
      final bool enabled = _animationSettings['enable_notifications'] ?? true;
      if (!enabled) {
        _notificationService.cancelProgress();
        return;
      }

      // Se o usuário dispensou manualmente a notificação nesta sessão, não a recria
      if (_notificationService.isProgressDismissedForSession) {
        return;
      }

      final int total = _items.length;
      final int bought = _items.where((it) => it.isBought).length;
      final double totalPrice = totalCost;

      if (total > 0) {
        _notificationService.showOrUpdateProgress(
          _service.currentMonthTitle, 
          bought, 
          total, 
          totalPrice,
          budget: budget,
        );
      } else {
        _notificationService.cancelProgress();
      }
    });
  }

  void refreshNotification() {
    _updateNotification();
  }

  void cancelAllNotifications() {
    _notificationService.cancelAll();
  }

  final Map<String, Future<void>?> _activeItemsSync = {};

  Future<void> _loadItems({bool force = false}) async {
    final String targetMonth = _service.currentMonthTitle;
    debugPrint('🔍 _loadItems: targetMonth="$targetMonth", force=$force, isSyncEnabled=$isSyncEnabled, cacheKeys=${_itemsCache.keys.toList()}');
    
    // 1. Check memory cache first — instant, synchronous return
    if (_itemsCache.containsKey(targetMonth) && !force) {
      final wasAlreadyLoaded = identical(_items, _itemsCache[targetMonth]!);
      _items = _itemsCache[targetMonth]!;
      debugPrint('🔍 _loadItems: HIT memory cache → ${_items.length} itens');
      _isLoading = false;
      for (var it in _items) {
        final bc = Item.parseBarcode(it.barcode);
        if (bc != null && bc.isNotEmpty) {
          _nameToBarcodeCache[Utils.normalize(it.name)] = bc;
        }
      }
      if (!wasAlreadyLoaded) {
        _safeNotify();
      }
      _updateNotification();
      
      final lastSync = _lastItemsSync[targetMonth];
      final bool isStale = lastSync == null ? false : DateTime.now().difference(lastSync).inMinutes > 5;
      _lastItemsSync.putIfAbsent(targetMonth, () => DateTime.now());
      if (!isStale) {
        return;
      }
      // Cache is stale — sync in background without blocking UI
      _runBackgroundSync(targetMonth);
      return;
    }
    
    // 2. Check SQLite for local data
    bool hasLocalData = false;
    try {
      final localItems = await _dbHelper.getItems(targetMonth);
      debugPrint('🔍 _loadItems: SQLite retornou ${localItems.length} itens para "$targetMonth"');
      if (localItems.isNotEmpty) {
        _items = localItems;
        _itemsCache[targetMonth] = localItems;
        _lastItemsSync[targetMonth] = DateTime.now();
        hasLocalData = true;
        _isLoading = false; 
        for (var it in localItems) {
          final bc = Item.parseBarcode(it.barcode);
          if (bc != null && bc.isNotEmpty) {
            _nameToBarcodeCache[Utils.normalize(it.name)] = bc;
          }
        }
        final prefs = await SharedPreferences.getInstance();
        _updatePriceHistoryWithItemList(localItems, targetMonth, prefs);
        _fillMissingBarcodesInCurrentItems(notify: false);
        _safeNotify();
        _updateNotification();
      }
    } catch (e) {
      debugPrint('Erro ao ler itens do SQLite: $e');
    }
    
    // 3. If no local data at all, show the blocking loader
    if (!hasLocalData) {
      debugPrint('🔍 _loadItems: SEM dados locais para "$targetMonth". isSyncEnabled=$isSyncEnabled');
      _items = [];
      if (!isSyncEnabled) {
        _isLoading = false;
        _safeNotify();
        return;
      }
      _isLoading = true;
      _safeNotify();
      
      // Must await sync — user has nothing to see yet
      try {
        if (_activeItemsSync.containsKey(targetMonth)) {
          await _activeItemsSync[targetMonth];
        } else {
          final syncFuture = _syncItemsCloudBackground(targetMonth);
          _activeItemsSync[targetMonth] = syncFuture;
          await syncFuture;
        }
      } finally {
        _activeItemsSync.remove(targetMonth);
        _isLoading = false;
        _safeNotify();
      }
      return;
    }
    
    // 4. Has local data — sync in background without blocking
    if (force) {
      // Pull-to-refresh: await so caller knows when it's done
      await _runBackgroundSyncAwaitable(targetMonth);
    } else {
      _runBackgroundSync(targetMonth);
    }
  }

  Future<void> loadItems({bool force = false}) async {
    await initialization;
    await _loadItems(force: force);
  }

  /// Runs cloud sync in the background without blocking the UI.
  /// Used when local data is already displayed.
  void _runBackgroundSync(String targetMonth) {
    if (_activeItemsSync.containsKey(targetMonth)) return; // Already syncing
    
    _isSyncingBackground = true;
    _safeNotify();
    
    final syncFuture = _syncItemsCloudBackground(targetMonth);
    _activeItemsSync[targetMonth] = syncFuture;
    
    syncFuture.whenComplete(() {
      _activeItemsSync.remove(targetMonth);
      _isSyncingBackground = false;
      _safeNotify();
    });
  }

  /// Awaitable version of background sync for pull-to-refresh.
  Future<void> _runBackgroundSyncAwaitable(String targetMonth) async {
    if (_activeItemsSync.containsKey(targetMonth)) {
      await _activeItemsSync[targetMonth];
      return;
    }
    
    _isSyncingBackground = true;
    _safeNotify();
    
    try {
      final syncFuture = _syncItemsCloudBackground(targetMonth);
      _activeItemsSync[targetMonth] = syncFuture;
      await syncFuture;
    } finally {
      _activeItemsSync.remove(targetMonth);
      _isSyncingBackground = false;
      _safeNotify();
    }
  }

  Future<void> _syncItemsCloudBackground(String target) async {
    if (!isSyncEnabled) return;
    if (!_isSyncQueueLoaded) {
      await loadSyncQueue();
    }

    if (_syncQueue.any((op) => op.month == target)) {
      debugPrint('Sync de itens evitado para o mês $target: existem operações pendentes na fila.');
      return;
    }

    final int startMutationVersion = _localMutationVersion[target] ?? 0;

    try {
      final freshItems = await _service.getItems(title: target);

      if ((_localMutationVersion[target] ?? 0) != startMutationVersion ||
          _syncQueue.any((op) => op.month == target)) {
        debugPrint('Sync de itens descartado para o mês $target: alteração local concorrente detectada.');
        return;
      }

      List<Item> localCachedItems = _itemsCache[target] ?? const [];
      if (localCachedItems.isEmpty) {
        try {
          localCachedItems = await _dbHelper.getItems(target);
        } catch (_) {}
      }

      final result = await _reconcileCloudItems(
        target,
        freshItems,
        localCachedItems,
      );

      if (result.pushedToCloud) {
        _service.overwriteAllItems(target, result.mergedItems).then((_) {
          _clearMonthDirty(target);
        }).catchError((e) {
          debugPrint('Aviso ao sincronizar itens locais mesclados para a nuvem ($target): $e');
        });
      }
      _lastSyncError = null;
      _safeNotify();
    } catch (e) {
      final errStr = e.toString();
      final cleanErr = (errStr.contains('<!DOCTYPE html>') || errStr.toLowerCase().contains('<html'))
          ? 'FormatException: Resposta HTML inválida do Sheets API (portal captivo ou erro do servidor)'
          : errStr;
      debugPrint('Erro Sync Background: $cleanErr');
      _lastSyncError = cleanErr;
      _safeNotify();
    }
  }

  /// Reconcilia itens vindos da nuvem com o estado local, respeitando tombstones de exclusão
  /// e preservando códigos de barra locais.
  Future<({List<Item> mergedItems, bool pushedToCloud})> _reconcileCloudItems(
    String target,
    List<Item> freshItems,
    List<Item> localCachedItems,
  ) async {
    final deletedKeys = await _getDeletedItemKeys(target);
    bool isTombstoned(Item it) {
      final norm = Utils.normalize(it.name);
      if (deletedKeys.contains(norm)) return true;
      final bc = Item.parseBarcode(it.barcode);
      if (bc != null && deletedKeys.contains('bc:$bc')) return true;
      return false;
    }

    final filteredCloud = freshItems.where((it) => !isTombstoned(it)).toList();
    final activeLocal = localCachedItems.where((it) => !isTombstoned(it)).toList();
    final bool removedDeletedFromCloud = filteredCloud.length != freshItems.length;
    final bool isDirtyLocally = _dirtyMonths.contains(target);

    // NUNCA esvazia uma lista local preenchida se a aba na nuvem vier vazia
    if (filteredCloud.isEmpty && activeLocal.isNotEmpty) {
      debugPrint('Aba na nuvem está vazia para o mês $target, mas local possui ${activeLocal.length} itens. Preservando e reenviando para a nuvem.');
      final reindexedLocal = [
        for (int i = 0; i < activeLocal.length; i++) activeLocal[i].copyWith(index: i + 7),
      ];
      _rememberBarcodesFromList(reindexedLocal);
      if (target == _service.currentMonthTitle) {
        _items = List<Item>.from(reindexedLocal);
        _itemsCache[target] = List<Item>.from(reindexedLocal);
        _lastItemsSync[target] = DateTime.now();
      } else {
        _itemsCache[target] = List<Item>.from(reindexedLocal);
      }
      _updateLocalMetrics();
      await _persistItemsLocal(target, reindexedLocal, contextLabel: 'itens preservados');
      return (mergedItems: reindexedLocal, pushedToCloud: true);
    }

    final Map<String, Item> localByName = {};
    final Map<String, Item> localByBarcode = {};
    for (final loc in activeLocal) {
      localByName[Utils.normalize(loc.name)] = loc;
      final bc = Item.parseBarcode(loc.barcode);
      if (bc != null && bc.isNotEmpty) {
        localByBarcode[bc] = loc;
      }
    }

    // Preserva alterações locais (status comprado, preço, qtd, código de barras e mercado) quando houver edição pendente
    // ou quando o estado local estiver preenchido e a nuvem ainda estiver zerada/desatualizada.
    bool needsCloudPush = removedDeletedFromCloud;
    List<Item> mergedItems = filteredCloud.map((cloudItem) {
      final cloudBc = Item.parseBarcode(cloudItem.barcode);
      final norm = Utils.normalize(cloudItem.name);
      final localMatch = localByName[norm] ?? (cloudBc != null ? localByBarcode[cloudBc] : null);
      final preservedBc = cloudBc ??
          Item.parseBarcode(localMatch?.barcode) ??
          findBarcodeForProductName(cloudItem.name);
      final preservedMarket = (cloudItem.supermarket != null && cloudItem.supermarket!.trim().isNotEmpty)
          ? cloudItem.supermarket
          : localMatch?.supermarket;

      final bool localHasUnpushedFill = localMatch != null &&
          cloudItem.unitPrice <= 0.0 &&
          !cloudItem.isBought &&
          (localMatch.unitPrice > 0.0 || localMatch.isBought);

      if ((isDirtyLocally || localHasUnpushedFill) && localMatch != null) {
        final bool localChangedVsCloud =
            localMatch.isBought != cloudItem.isBought ||
            (localMatch.unitPrice - cloudItem.unitPrice).abs() > 0.001 ||
            (localMatch.quantity - cloudItem.quantity).abs() > 0.001 ||
            localMatch.name != cloudItem.name ||
            (preservedBc ?? '') != (cloudBc ?? '');
        if (localChangedVsCloud) {
          needsCloudPush = true;
        }
        return cloudItem.copyWith(
          name: localMatch.name,
          quantity: localMatch.quantity,
          unitPrice: localMatch.unitPrice,
          isKg: localMatch.isKg,
          category: localMatch.category,
          isBought: localMatch.isBought,
          barcode: preservedBc,
          supermarket: preservedMarket,
        );
      }

      return cloudItem.copyWith(
        barcode: preservedBc,
        supermarket: preservedMarket,
      );
    }).toList();

    // Preserva itens locais ativos ausentes na nuvem (arquitetura offline-first; exclusões usam tombstones)
    if (activeLocal.isNotEmpty) {
      final cloudNames = mergedItems.map((e) => Utils.normalize(e.name)).toSet();
      final cloudBarcodes = mergedItems
          .map((e) => Item.parseBarcode(e.barcode))
          .whereType<String>()
          .toSet();
      final missingFromCloud = activeLocal.where((loc) {
        final norm = Utils.normalize(loc.name);
        if (cloudNames.contains(norm)) return false;
        final bc = Item.parseBarcode(loc.barcode);
        if (bc != null && cloudBarcodes.contains(bc)) return false;
        return true;
      }).toList();
      if (missingFromCloud.isNotEmpty) {
        mergedItems = [...mergedItems, ...missingFromCloud];
        needsCloudPush = true;
      }
    }

    for (int i = 0; i < mergedItems.length; i++) {
      mergedItems[i] = mergedItems[i].copyWith(index: i + 7);
    }

    _rememberBarcodesFromList(mergedItems);

    if (target == _service.currentMonthTitle) {
      _items = mergedItems;
      _itemsCache[target] = List<Item>.from(mergedItems);
      _lastItemsSync[target] = DateTime.now();
    } else {
      _itemsCache[target] = List<Item>.from(mergedItems);
    }

    await _persistItemsLocal(target, mergedItems, contextLabel: 'itens reconciliados');

    final prefs = await SharedPreferences.getInstance();
    _updatePriceHistoryWithItemList(mergedItems, target, prefs);
    _updateLocalMetrics();

    return (mergedItems: mergedItems, pushedToCloud: needsCloudPush);
  }

  @visibleForTesting
  void clearDirtyMonthsForTesting() {
    _dirtyMonths.clear();
  }

  @visibleForTesting
  bool isMonthDirtyForTesting(String month) => _dirtyMonths.contains(month.trim());

  @visibleForTesting
  void setInFlightSyncOpForTesting(SyncOperation op) {
    _syncQueue.add(op);
    _inFlightSyncOpId = op.id;
  }

  @visibleForTesting
  void enqueueSyncOperationForTesting(String type, String month, Map<String, dynamic> payload) {
    final prevEmail = _activeUserEmail;
    _activeUserEmail ??= 'tester@example.com';
    _enqueueOperation(type, month, payload);
    _activeUserEmail = prevEmail;
  }

  @visibleForTesting
  void completeInFlightSyncOpForTesting(String opId, String month, int mutationVersionAtStart) {
    final bool hasConcurrentEdit =
        (_localMutationVersion[month] ?? 0) != mutationVersionAtStart ||
        _syncQueue.any((queued) =>
            queued.id != opId && queued.type == 'sync_items' && queued.month == month);
    if (!hasConcurrentEdit) {
      _clearMonthDirty(month);
    }
    _syncQueue.removeWhere((queued) => queued.id == opId);
    _inFlightSyncOpId = null;
  }

  @visibleForTesting
  int getLocalMutationVersionForTesting(String month) => _localMutationVersion[month] ?? 0;

  @visibleForTesting
  Future<List<Item>> reconcileCloudItemsForTesting(
    String target,
    List<Item> freshItems,
    List<Item> localCachedItems,
  ) async {
    final res = await _reconcileCloudItems(target, freshItems, localCachedItems);
    return res.mergedItems;
  }

  Future<void> _pushMissingLocalMonthToCloud(String monthTitle) async {
    if (!isSyncEnabled || DatabaseHelper.isDummySheetName(monthTitle)) return;
    try {
      final localItems = await _dbHelper.getItems(monthTitle);
      final details = await _dbHelper.getMonthDetails(monthTitle);
      final budget = (details?['budget'] as num?)?.toDouble();
      await _service.createNewMonth(monthTitle, false, initialBudget: budget);
      if (localItems.isNotEmpty) {
        await _service.overwriteAllItems(monthTitle, localItems);
      }
      debugPrint('☁️ Mês local "$monthTitle" (${localItems.length} itens) sincronizado com Google Sheets.');
    } catch (e) {
      debugPrint('Aviso ao enviar mês local "$monthTitle" para Google Sheets: $e');
    }
  }

  Future<void> _loadMonths() async {
    List<String> localMonths = [];
    try {
      await _dbHelper.recalculateAllMonthSummaries();
      localMonths = await _dbHelper.getMonthsByWorkspace(_currentWorkspace);
      debugPrint('🔍 _loadMonths: SQLite retornou ${localMonths.length} meses para workspace "$_currentWorkspace": $localMonths');
      _months = List.from(localMonths);
      final summaries = await _dbHelper.getMonthsSummaries();
      debugPrint('🔍 _loadMonths: summaries keys=${summaries.keys.toList()}');
      _cachedSummary.addAll(summaries);
      _safeNotify();
    } catch (e) {
      debugPrint('Erro ao carregar meses do SQLite: $e');
    }
    if (!isSyncEnabled) return;

    // Sincronização de planilhas via Google Sheets só se aplica ao workspace pessoal
    if (_currentWorkspace != 'personal') {
      debugPrint('🔍 _loadMonths: Workspace "$_currentWorkspace" mantido localmente.');
      return;
    }

    if (_isMonthsLoading) return;
    _isMonthsLoading = true;
    _safeNotify();
    
    try {
      final prefs = await SharedPreferences.getInstance();
      final deletedList = prefs.getStringList('explicitly_deleted_months') ?? const <String>[];
      final Set<String> explicitlyDeleted = deletedList.map((e) => e.trim().toLowerCase()).toSet();

      // Carrega abas da planilha no Google Sheets filtrando abas fantasmas e excluídas
      final rawFetched = await _service.getAvailableMonths();
      final fetchedMonths = rawFetched
          .where((m) => !DatabaseHelper.isDummySheetName(m) && !explicitlyDeleted.contains(m.trim().toLowerCase()))
          .toList();

      // Mescla de forma NÃO-DESTRUTIVA: preserva listas locais e adiciona novas listas da nuvem
      final localPersonalMonths = await _dbHelper.getMonthsByWorkspace('personal');
      final List<String> mergedMonths = [];
      final Set<String> seenLower = {};

      final List<String> missingInCloud = [];
      // 1. Preserva estritamente a ordem de criação local das listas
      for (final m in localPersonalMonths) {
        final key = m.trim().toLowerCase();
        if (DatabaseHelper.isDummySheetName(m) || explicitlyDeleted.contains(key)) continue;
        if (seenLower.add(key)) {
          mergedMonths.add(m);
          if (!fetchedMonths.any((f) => f.trim().toLowerCase() == key)) {
            missingInCloud.add(m);
          }
        }
      }

      // 2. Adiciona ao final apenas listas novas criadas externamente na nuvem
      for (final m in fetchedMonths) {
        final key = m.trim().toLowerCase();
        if (seenLower.add(key)) {
          mergedMonths.add(m);
        }
      }

      _months = mergedMonths;
      if (_months.isNotEmpty) {
        await _dbHelper.saveMonthsList(_months);
      }

      // Envia para o Google Sheets em background qualquer lista local que ainda não exista na planilha
      for (final missingMonth in missingInCloud) {
        _pushMissingLocalMonthToCloud(missingMonth);
      }

      await purgeObsoleteSyncOperations();

      // Load summaries
      final allSummaries = await _dbHelper.getMonthsSummaries();
      _cachedSummary.addAll(allSummaries);

      // Se o mês atual estiver na lista ativa, carrega seu resumo para o dashboard, senão zera o painel
      final currentName = realCurrentMonthName;
      if (_months.contains(currentName)) {
        if (_cachedSummary.containsKey(currentName)) {
          _dashboardData = _cachedSummary[currentName]!;
        }
      } else {
        _dashboardData = {
          'budget': 0.0,
          'total': 0.0,
          'balance': 0.0,
          'totalItems': 0.0,
          'boughtItems': 0.0,
        };
      }
      _lastSyncError = null;
    } catch (e) {
      debugPrint('Erro ao sincronizar meses com Google Sheets: $e');
      _lastSyncError = e.toString();
    } finally {
      _isMonthsLoading = false;
      _safeNotify();
    }
  }

  Future<void> loadMonths() async {
    await initialization;
    await _dbHelper.recoverAndConsolidateUserData();
    await _loadMonths();
  }

  /// Força a auto-recuperação de qualquer lista/itens a partir de backups locais
  Future<void> recoverUserData() async {
    await initialization;
    await _dbHelper.recoverAndConsolidateUserData();
    _itemsCache.clear();
    await _loadMonths();
    if (_months.contains(currentMonth)) {
      await switchMonth(currentMonth);
    }
    _safeNotify();
  }

  Future<void> _switchMonth(String month) async {
    debugPrint('🔍 _switchMonth: month="$month", cacheHit=${_itemsCache.containsKey(month)}, cacheSize=${_itemsCache[month]?.length ?? -1}');
    _badgeInfoCache.clear();
    _hasExceededBudgetAlerted = false;
    // Update items list synchronously using memory cache if available to prevent lag or flashing
    if (_itemsCache.containsKey(month)) {
      _items = _itemsCache[month]!;
      _isLoading = false;
    } else {
      try {
        final local = await _dbHelper.getItems(month);
        if (local.isNotEmpty) {
          _items = local;
          _itemsCache[month] = local;
          _isLoading = false;
        } else {
          _items = [];
          _isLoading = true;
        }
      } catch (_) {
        _items = [];
        _isLoading = true;
      }
    }
    _safeNotify();
    _updateNotification();

    _service.setCurrentTitle(month);
    
    try {
      final summaries = await _dbHelper.getMonthsSummaries();
      if (summaries.containsKey(month)) {
        _cachedSummary[month] = summaries[month]!;
      }
    } catch (e) {
      debugPrint('Erro ao ler resumo no switchMonth: $e');
    }

    await _loadItems();
    await loadMonthMetadata(month);
    detectNearbySupermarket(notify: false);
    
    final hasPendingCreate = _syncQueue.any((op) => op.type == 'create_month' && op.month == month);
    if (isSyncEnabled && !hasPendingCreate) {
      _service.init(title: month).catchError((e) {
        debugPrint('Erro ao inicializar GSheets para o mês $month em switchMonth: $e');
      });
    } else {
      debugPrint('Inicialização do GSheets evitada em switchMonth para o mês $month: criação ainda pendente ou sincronização desativada.');
    }
    await startSyncListeningForMonth(month);
  }

  Future<void> switchMonth(String month) async {
    await initialization;
    await _switchMonth(month);
  }

  Future<List<Item>> _resolveItemsForMonth(String month) async {
    if (month == _service.currentMonthTitle && _items.isNotEmpty) {
      return List.from(_items);
    }
    if (_itemsCache.containsKey(month) && _itemsCache[month]!.isNotEmpty) {
      return List.from(_itemsCache[month]!);
    }
    if (month == _service.currentMonthTitle && _items.isEmpty && _itemsCache.containsKey(month)) {
      return List.from(_itemsCache[month]!);
    }
    try {
      final dbItems = await _dbHelper.getItems(month);
      if (dbItems.isNotEmpty) {
        _itemsCache[month] = List.from(dbItems);
      }
      return dbItems;
    } catch (_) {
      return List.from(_itemsCache[month] ?? const []);
    }
  }

  Item _buildExportedItem(
    Item source, {
    required bool resetPrices,
    required bool resetQuantities,
    required bool resetBought,
    String? preservedBarcodeOverride,
  }) {
    final String? effectiveBc = Item.parseBarcode(preservedBarcodeOverride) ??
        Item.parseBarcode(source.barcode) ??
        findBarcodeForProductName(source.name);
    final double qty = resetQuantities
        ? 0.0
        : (source.quantity > 0 ? source.quantity : 1.0);
    final double price = resetPrices ? 0.0 : source.unitPrice;
    return Item(
      name: source.name,
      quantity: qty,
      unitPrice: price,
      isKg: source.isKg,
      category: source.category.isNotEmpty ? source.category : suggestCategoryForName(source.name),
      isBought: resetBought ? false : source.isBought,
      barcode: effectiveBc,
      supermarket: source.supermarket,
    );
  }

  /// Lista todas as listas disponíveis ordenadas pela mais completa (mais itens e EANs),
  /// para o usuário escolher de qual lista exportar itens mantendo os códigos de barras.
  Future<List<MonthExportSummary>> getAvailableSourceMonthsSummary({String? excludeMonth}) async {
    await initialization;
    final List<MonthExportSummary> list = [];
    final String? excludedNorm = excludeMonth?.trim().toLowerCase();

    for (final m in _months) {
      if (excludedNorm != null && m.trim().toLowerCase() == excludedNorm) continue;
      final items = await _resolveItemsForMonth(m);
      int count = items.length;
      int barcodeCount = 0;
      double total = 0.0;
      if (items.isNotEmpty) {
        for (final it in items) {
          final bc = Item.parseBarcode(it.barcode) ?? findBarcodeForProductName(it.name);
          if (bc != null && bc.isNotEmpty) barcodeCount++;
          if (it.isBought) total += it.totalPrice;
        }
      } else {
        final summary = _cachedSummary[m];
        count = (summary?['totalItems'] ?? 0.0).toInt();
        total = summary?['total'] ?? 0.0;
      }

      list.add(MonthExportSummary(
        title: m,
        itemCount: count,
        barcodeCount: barcodeCount,
        total: total,
        isFinalized: isMonthFinalized(m),
      ));
    }

    list.sort((a, b) {
      final cmpCount = b.itemCount.compareTo(a.itemCount);
      if (cmpCount != 0) return cmpCount;
      return b.barcodeCount.compareTo(a.barcodeCount);
    });

    if (list.isNotEmpty && list.first.itemCount > 0) {
      final first = list.first;
      list[0] = MonthExportSummary(
        title: first.title,
        itemCount: first.itemCount,
        barcodeCount: first.barcodeCount,
        total: first.total,
        isFinalized: first.isFinalized,
        isMostComplete: true,
      );
    }

    return list;
  }

  /// Exporta itens de [sourceMonth] para [targetMonth] preservando códigos de barra (EAN).
  /// Permite substituir toda a lista ou mesclar/substituir itens equivalentes sem duplicar,
  /// opcionalmente zerando preços para facilitar apenas a atualização na próxima compra.
  Future<ReceiptMergeResult> exportItemsFromMonth({
    required String sourceMonth,
    required String targetMonth,
    bool resetPrices = true,
    bool resetQuantities = false,
    bool resetBought = true,
    bool replaceExisting = false,
  }) async {
    await initialization;
    if (sourceMonth.trim().isEmpty ||
        targetMonth.trim().isEmpty ||
        sourceMonth == targetMonth ||
        isMonthFinalized(targetMonth)) {
      return const ReceiptMergeResult(addedCount: 0, updatedCount: 0);
    }

    final sourceItems = await _resolveItemsForMonth(sourceMonth);
    if (sourceItems.isEmpty) {
      return const ReceiptMergeResult(addedCount: 0, updatedCount: 0);
    }

    final targetItems = await _resolveItemsForMonth(targetMonth);
    int updatedCount = 0;
    int addedCount = 0;
    int preservedBarcodesCount = 0;
    List<Item> resultingItems = [];

    if (replaceExisting) {
      // Ao substituir toda a lista, reaproveita códigos de barras de ambos os lados
      final Map<String, String> targetBarcodeByName = {};
      for (final oldIt in targetItems) {
        final bc = Item.parseBarcode(oldIt.barcode);
        if (bc != null && bc.isNotEmpty) {
          targetBarcodeByName[Utils.normalize(oldIt.name)] = bc;
        }
      }

      final Set<String> exportedNames = {};
      for (final src in sourceItems) {
        final norm = Utils.normalize(src.name);
        if (exportedNames.contains(norm)) continue;
        exportedNames.add(norm);
        final exported = _buildExportedItem(
          src,
          resetPrices: resetPrices,
          resetQuantities: resetQuantities,
          resetBought: resetBought,
          preservedBarcodeOverride: targetBarcodeByName[norm],
        );
        if (exported.barcode != null && exported.barcode!.isNotEmpty) {
          preservedBarcodesCount++;
        }
        resultingItems.add(exported);
        addedCount++;
      }

      final removedOld = targetItems
          .where((old) => !exportedNames.contains(Utils.normalize(old.name)))
          .toList();
      if (removedOld.isNotEmpty) {
        await _markItemsDeleted(targetMonth, removedOld);
      }
    } else {
      resultingItems = List.from(targetItems);
      final matchRes = ReceiptItemMatcher.matchItems(
        receiptItems: sourceItems,
        cartItems: resultingItems,
        barcodeNameResolver: (bc) => findProductByBarcode(bc)?['name'] as String?,
      );

      final Set<int> updatedPositions = {};
      for (int sIdx = 0; sIdx < sourceItems.length; sIdx++) {
        final src = sourceItems[sIdx];
        final cartPos = matchRes.receiptToCartIndex[sIdx];

        if (cartPos != null && cartPos >= 0 && cartPos < resultingItems.length) {
          if (!updatedPositions.add(cartPos)) continue;
          final existing = resultingItems[cartPos];
          final effectiveBc = Item.parseBarcode(existing.barcode) ??
              Item.parseBarcode(src.barcode) ??
              findBarcodeForProductName(existing.name) ??
              findBarcodeForProductName(src.name);
          final double newPrice = resetPrices
              ? 0.0
              : (src.unitPrice > 0 ? src.unitPrice : existing.unitPrice);
          final double newQty = resetQuantities
              ? (existing.quantity > 0 ? existing.quantity : 0.0)
              : (src.quantity > 0 ? src.quantity : existing.quantity);
          final updated = existing.copyWith(
            quantity: newQty,
            unitPrice: newPrice,
            isKg: existing.isKg || src.isKg,
            isBought: resetBought ? false : existing.isBought,
            barcode: effectiveBc,
            supermarket: src.supermarket ?? existing.supermarket,
          );
          resultingItems[cartPos] = updated;
          if (effectiveBc != null && effectiveBc.isNotEmpty) {
            preservedBarcodesCount++;
          }
          updatedCount++;
        } else {
          final exported = _buildExportedItem(
            src,
            resetPrices: resetPrices,
            resetQuantities: resetQuantities,
            resetBought: resetBought,
          );
          if (exported.barcode != null && exported.barcode!.isNotEmpty) {
            preservedBarcodesCount++;
          }
          resultingItems.add(exported);
          addedCount++;
        }
      }
    }

    for (int i = 0; i < resultingItems.length; i++) {
      resultingItems[i] = resultingItems[i].copyWith(index: i + 7);
    }

    _rememberBarcodesFromList(resultingItems);
    await _clearDeletedItems(targetMonth, resultingItems);
    _bumpLocalMutation(targetMonth);
    _itemsCache[targetMonth] = List.from(resultingItems);

    if (targetMonth == _service.currentMonthTitle) {
      _items = List.from(resultingItems);
      _updateLocalMetrics(checkBudget: true);
      _safeNotify();
    } else {
      final oldSummary = _cachedSummary[targetMonth] ?? {};
      final double budget = oldSummary['budget'] ?? 0.0;
      double total = 0.0;
      double boughtCount = 0.0;
      for (final it in resultingItems) {
        if (it.isBought) {
          total += it.totalPrice;
          boughtCount++;
        }
      }
      _cachedSummary[targetMonth] = {
        ...oldSummary,
        'budget': budget,
        'total': total,
        'balance': budget - total,
        'totalItems': resultingItems.length.toDouble(),
        'boughtItems': boughtCount,
      };
      _safeNotify();
    }

    await _persistItemsLocal(targetMonth, resultingItems, contextLabel: 'itens exportados para "$targetMonth"');

    _enqueueOperation('sync_items', targetMonth, {});
    return ReceiptMergeResult(
      addedCount: addedCount,
      updatedCount: updatedCount,
      preservedBarcodesCount: preservedBarcodesCount,
    );
  }

  Future<void> createNewMonth(
    String title, 
    bool useTemplate, 
    {
      double? initialBudget,
      String? purpose,
      String? workspace,
      String? sourceMonth,
      bool resetPrices = true,
      bool resetQuantities = false,
    }
  ) async {
    await initialization;
    String resolvedSourceMonth = '';
    final activeWs = workspace ?? _currentWorkspace;
    final activePurpose = purpose ?? 'geral';

    // Se o mês estava marcado como excluído anteriormente, remove da lista de excluídos
    try {
      final prefs = await SharedPreferences.getInstance();
      final deleted = prefs.getStringList('explicitly_deleted_months') ?? <String>[];
      if (deleted.any((e) => e.trim().toLowerCase() == title.trim().toLowerCase())) {
        deleted.removeWhere((e) => e.trim().toLowerCase() == title.trim().toLowerCase());
        await prefs.setStringList('explicitly_deleted_months', deleted);
      }
    } catch (_) {}
    
    bool hasTemplateItemsToSync = false;
    if (!_months.contains(title)) {
      _months.add(title);
      _itemsCache[title] = []; // Initialize empty memory cache
      _currentMonthPurpose = activePurpose;
      
      final initialData = {
        'budget': initialBudget ?? 0.0,
        'total': 0.0,
        'balance': initialBudget ?? 0.0,
        'totalItems': 0.0,
        'boughtItems': 0.0,
      };
      _cachedSummary[title] = initialData;
      
      await _enqueueDbWrite(() async {
        try {
          await _dbHelper.insertMonth(
            title,
            budget: initialBudget ?? 0.0,
            total: 0.0,
            balance: initialBudget ?? 0.0,
            totalItems: 0.0,
            boughtItems: 0.0,
            purpose: activePurpose,
            workspace: activeWs,
          );
        } catch (e) {
          debugPrint('Erro ao criar mês no SQLite: $e');
        }
      });

      if (useTemplate) {
        List<Item> sourceItems = [];

        // 1. Se o usuário escolheu explicitamente a lista de origem, usa ela!
        if (sourceMonth != null && sourceMonth.trim().isNotEmpty && _months.contains(sourceMonth.trim())) {
          resolvedSourceMonth = sourceMonth.trim();
          sourceItems = await _resolveItemsForMonth(resolvedSourceMonth);
        }

        // 2. Fallback: lista com mais itens disponível, ou mês atual
        if (sourceItems.isEmpty) {
          final current = _service.currentMonthTitle;
          if (current.isNotEmpty && current != title && _months.contains(current)) {
            final currentItems = await _resolveItemsForMonth(current);
            if (currentItems.isNotEmpty) {
              resolvedSourceMonth = current;
              sourceItems = currentItems;
            }
          }
        }
        if (sourceItems.isEmpty) {
          final candidates = await getAvailableSourceMonthsSummary(excludeMonth: title);
          for (final cand in candidates) {
            final items = await _resolveItemsForMonth(cand.title);
            if (items.isNotEmpty) {
              resolvedSourceMonth = cand.title;
              sourceItems = items;
              break;
            }
          }
        }
        
        if (sourceItems.isNotEmpty) {
          try {
            final List<Item> templateItems = [];
            int nextIndex = 7;
            for (var it in sourceItems) {
              templateItems.add(_buildExportedItem(
                it,
                resetPrices: resetPrices,
                resetQuantities: resetQuantities,
                resetBought: true,
              ).copyWith(index: nextIndex++));
            }
            _rememberBarcodesFromList(templateItems);
            _bumpLocalMutation(title);
            _itemsCache[title] = List<Item>.from(templateItems);
            _cachedSummary[title] = {
              ...initialData,
              'totalItems': templateItems.length.toDouble(),
            };
            await _persistItemsLocal(title, templateItems, contextLabel: 'itens de modelo da nova lista "$title"');
            hasTemplateItemsToSync = true;
          } catch (e) {
            debugPrint('Erro ao decodificar template da lista "$resolvedSourceMonth" localmente no SQLite: $e');
          }
        }
      }

      if (!hasTemplateItemsToSync) {
        _scheduleLocalBackupSnapshot();
      }
      _safeNotify();
    }
    
    _enqueueOperation('create_month', title, {
      'title': title,
      'useTemplate': useTemplate,
      'initialBudget': initialBudget,
      'sourceMonth': resolvedSourceMonth,
      'resetPrices': resetPrices,
      'resetQuantities': resetQuantities,
    });
    if (hasTemplateItemsToSync) {
      _enqueueOperation('sync_items', title, {});
    }
    
    await _switchMonth(title);
  }

  Future<void> renameMonth(String oldTitle, String newTitle) async {
    await initialization;
    // Se o novo nome estava marcado como excluído anteriormente, remove para que o app não apague a lista ao reiniciar
    try {
      final prefs = await SharedPreferences.getInstance();
      final deleted = prefs.getStringList('explicitly_deleted_months') ?? <String>[];
      if (deleted.any((e) => e.trim().toLowerCase() == newTitle.trim().toLowerCase())) {
        deleted.removeWhere((e) => e.trim().toLowerCase() == newTitle.trim().toLowerCase());
        await prefs.setStringList('explicitly_deleted_months', deleted);
      }
    } catch (_) {}

    final idx = _months.indexOf(oldTitle);
    if (idx != -1) {
      _months[idx] = newTitle;
      
      await _enqueueDbWrite(() async {
        try {
          await _dbHelper.renameMonth(oldTitle, newTitle);
        } catch (e) {
          debugPrint('Erro ao renomear mês no SQLite: $e');
        }
      });
      if (_itemsCache.containsKey(oldTitle)) {
        _itemsCache[newTitle] = _itemsCache.remove(oldTitle)!;
      }
      if (_dirtyMonths.remove(oldTitle.trim())) {
        _markMonthDirty(newTitle);
      }
      _scheduleLocalBackupSnapshot();
      
      if (_cachedSummary.containsKey(oldTitle)) {
        _cachedSummary[newTitle] = _cachedSummary.remove(oldTitle)!;
      }
      
      if (_service.currentMonthTitle == oldTitle) {
        _service.setCurrentTitle(newTitle);
      }
      _safeNotify();
    }
    
    _enqueueOperation('rename_month', oldTitle, {
      'oldTitle': oldTitle,
      'newTitle': newTitle,
    });
  }

  Future<void> deleteMonth(String title) async {
    await initialization;
    // Registra a exclusão explícita pelo usuário para que a recuperação automática respeite a decisão
    try {
      final prefs = await SharedPreferences.getInstance();
      final deleted = prefs.getStringList('explicitly_deleted_months') ?? <String>[];
      final titleNorm = title.trim();
      final titleLower = titleNorm.toLowerCase();
      if (!deleted.any((e) => e.trim().toLowerCase() == titleLower)) {
        deleted.add(titleNorm);
        await prefs.setStringList('explicitly_deleted_months', deleted);
      }
      final rawSnap = prefs.getString('local_backup_carts_v1');
      if (rawSnap != null && rawSnap.isNotEmpty) {
        final decoded = jsonDecode(rawSnap);
        if (decoded is Map<String, dynamic>) {
          decoded.removeWhere((k, _) => k.trim().toLowerCase() == titleLower);
          await prefs.setString('local_backup_carts_v1', jsonEncode(decoded));
        }
      }

      // Purga registros desta lista dos caches de histórico para evitar restauração fantasma
      final allKeys = prefs.getKeys();
      for (final k in allKeys.where((k) => k.startsWith('cache_price_history_v2'))) {
        final rawH = prefs.getString(k);
        if (rawH != null && rawH.isNotEmpty) {
          try {
            final decodedH = jsonDecode(rawH);
            if (decodedH is Map<String, dynamic>) {
              bool changed = false;
              for (final entry in decodedH.entries) {
                if (entry.value is List) {
                  final list = entry.value as List;
                  final origLen = list.length;
                  list.removeWhere((item) => item is Map && item['month']?.toString().trim().toLowerCase() == titleLower);
                  if (list.length != origLen) changed = true;
                }
              }
              if (changed) {
                await prefs.setString(k, jsonEncode(decodedH));
              }
            }
          } catch (_) {}
        }
      }
      for (final k in allKeys.where((k) => k.startsWith('quick_summary'))) {
        final rawQ = prefs.getString(k);
        if (rawQ != null && rawQ.isNotEmpty) {
          try {
            final qMap = jsonDecode(rawQ);
            if (qMap is Map && qMap['month']?.toString().trim().toLowerCase() == titleLower) {
              await prefs.remove(k);
            }
          } catch (_) {}
        }
      }
    } catch (_) {}

    // Purgar qualquer operação pendente na fila para este mês excluído
    _syncQueue.removeWhere((op) => op.month == title);
    await _saveSyncQueue();

      _deletedItemKeysCache.remove(title.trim().toLowerCase());
      _clearMonthDirty(title);
      _localMutationVersion.remove(title);

      if (_months.contains(title)) {
      _months.remove(title);
      
      try {
        await _dbHelper.deleteMonth(title);
        _itemsCache.remove(title);
      } catch (e) {
        debugPrint('Erro ao deletar mês no SQLite: $e');
      }
      
      _cachedSummary.remove(title);
      
      if (_service.currentMonthTitle == title && _months.isNotEmpty) {
        final target = findVigentMonth(_months) ?? _months.last;
        await _switchMonth(target);
      }
      _safeNotify();
    }
    
    // Se a sincronização com a nuvem estiver ativa, dispara a exclusão no Google Sheets
    if (isSyncEnabled) {
      try {
        await _service.deleteMonth(title);
      } catch (e) {
        debugPrint('Aviso ao excluir aba "$title" no Google Sheets: $e');
      }
    }
  }

  Future<void> finalizeMonth(String month, {bool finalize = true}) async {
    await initialization;
    try {
      final summary = _cachedSummary[month] ?? {'budget': 0.0, 'total': 0.0, 'balance': 0.0, 'totalItems': 0.0, 'boughtItems': 0.0};
      summary['isFinalized'] = finalize ? 1.0 : 0.0;
      await _dbHelper.updateMonthSummary(month, summary);
    } catch (e) {
      debugPrint('Erro ao finalizar mês no SQLite: $e');
    }
    _safeNotify();
    
    _enqueueOperation('finalize_month', month, {'isFinalized': finalize});

    // Compartilha automaticamente todas as compras do mês finalizado com a comunidade
    if (finalize) {
      if (month == _service.currentMonthTitle) {
        _notificationService.cancelProgress();
      }
      CommunityPriceService.instance.syncMonthPurchases(month, _items).catchError((e) {
        debugPrint('Erro ao sincronizar compras do carrinho finalizado: $e');
      });
    }
  }

  Future<void> updateBudget(double newBudget) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) {
      debugPrint('Erro: Tentativa de editar orçamento de um mês finalizado.');
      return;
    }
    try {
      final summary = _cachedSummary[month] ?? {'budget': 0.0, 'total': 0.0, 'balance': 0.0, 'totalItems': 0.0, 'boughtItems': 0.0};
      summary['budget'] = newBudget;
      summary['balance'] = newBudget - (summary['total'] ?? 0.0);
      await _dbHelper.updateMonthSummary(month, summary);
    } catch (e) {
      debugPrint('Erro ao atualizar orçamento no SQLite: $e');
    }
    _updateLocalMetrics(checkBudget: true);
    _safeNotify();
    
    _enqueueOperation('update_budget', month, {'budget': newBudget});
  }

  Future<void> addItem(Item item) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) {
      debugPrint('Erro: Tentativa de adicionar item em um mês finalizado.');
      return;
    }
    
    final String? effectiveBarcode = Item.parseBarcode(item.barcode) ??
        findBarcodeForProductName(item.name);
    
    final String? effectiveSupermarket = (item.supermarket != null && item.supermarket!.trim().isNotEmpty)
        ? item.supermarket!.trim()
        : (_selectedSupermarketFilter ?? _detectedSupermarket?['name']);

    final nextIndex = _items.isEmpty ? 7 : (_items.last.index ?? 6) + 1;
    final newItem = Item(
      index: nextIndex,
      name: item.name,
      quantity: item.quantity,
      unitPrice: item.unitPrice,
      isKg: item.isKg,
      category: item.category,
      isBought: item.isBought,
      barcode: effectiveBarcode,
      supermarket: effectiveSupermarket,
    );
    
    _items.add(newItem);
    _bumpLocalMutation(month);
    _itemsCache[month] = List.from(_items);
    _rememberBarcode(newItem.name, effectiveBarcode);
    _updateLocalMetrics(triggerItem: newItem, checkBudget: true);
    _safeNotify();
    
    final prefs = await SharedPreferences.getInstance();
    _addOrUpdatePriceHistoryCache(newItem, month, prefs);
    
    await _clearDeletedItems(month, [newItem]);
    await _persistItemsLocal(month, _items, contextLabel: 'item adicionado');

    // Compartilha obrigatoriamente e de forma automática na base da comunidade
    if (newItem.unitPrice > 0) {
      final market = (newItem.supermarket != null && newItem.supermarket!.trim().isNotEmpty)
          ? newItem.supermarket!.trim()
          : (_selectedSupermarketFilter ?? _detectedSupermarket?['name'] ?? CommunityPriceService.defaultStoreName);
      final lat = (_detectedSupermarket?['latitude'] as num?)?.toDouble() ?? 
          (market == CommunityPriceService.defaultStoreName ? CommunityPriceService.defaultStoreLat : null);
      final lng = (_detectedSupermarket?['longitude'] as num?)?.toDouble() ?? 
          (market == CommunityPriceService.defaultStoreName ? CommunityPriceService.defaultStoreLng : null);

      CommunityPriceService.instance.publishPrice(
        productName: newItem.name,
        price: newItem.unitPrice,
        supermarketName: market,
        category: newItem.category,
        unit: newItem.isKg ? 'kg' : 'un',
        latitude: lat,
        longitude: lng,
        submittedBy: _activeUserDisplayName,
        verifiedReceipt: false,
        createdAt: DatabaseHelper.parseDateFromMonthTitle(month),
      ).catchError((_) => false);
    }
    
    // Notifica outros dispositivos sincronizados via peer-sync em tempo real
    getSyncIdForMonth(month).then((sid) {
      if (sid != null && sid.isNotEmpty) {
        SharedListSyncService.instance.publishAction(
          syncId: sid,
          action: 'add',
          data: {
            'name': newItem.name,
            'quantity': newItem.quantity,
            'unitPrice': newItem.unitPrice,
            'category': newItem.category,
            'isKg': newItem.isKg,
            'isBought': newItem.isBought,
            'barcode': newItem.barcode,
          },
        );
      }
    });

    _enqueueOperation('sync_items', month, {});
  }

  Future<void> updateItem(Item item) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) {
      debugPrint('Erro: Tentativa de atualizar item em um mês finalizado.');
      return;
    }
    int idx = item.index != null ? _items.indexWhere((it) => it.index == item.index) : -1;
    if (idx == -1 && item.index == null) {
      final norm = Utils.normalize(item.name);
      idx = _items.indexWhere((it) => Utils.normalize(it.name) == norm);
    }
    if (idx != -1) {
      final existingItem = _items[idx];
      final String? effectiveBarcode = Item.parseBarcode(item.barcode) ??
          Item.parseBarcode(existingItem.barcode) ??
          findBarcodeForProductName(item.name);
      final String? effectiveSupermarket = (item.supermarket != null && item.supermarket!.trim().isNotEmpty)
          ? item.supermarket!.trim()
          : (existingItem.supermarket ?? _selectedSupermarketFilter ?? _detectedSupermarket?['name']);
      final updatedItem = item.copyWith(
        index: existingItem.index ?? item.index,
        barcode: effectiveBarcode,
        supermarket: effectiveSupermarket,
      );

      _items[idx] = updatedItem;
      _bumpLocalMutation(month);
      _itemsCache[month] = List.from(_items);
      _rememberBarcode(updatedItem.name, effectiveBarcode);
      _updateLocalMetrics(triggerItem: updatedItem, checkBudget: true);
      _safeNotify();
      
      final prefs = await SharedPreferences.getInstance();
      _addOrUpdatePriceHistoryCache(updatedItem, month, prefs);
      
      await _clearDeletedItems(month, [updatedItem]);
      await _persistItemsLocal(month, _items, contextLabel: 'item atualizado');

      // Compartilha obrigatoriamente e de forma automática na base da comunidade
      if (updatedItem.unitPrice > 0) {
        final market = (updatedItem.supermarket != null && updatedItem.supermarket!.trim().isNotEmpty)
            ? updatedItem.supermarket!.trim()
            : (_selectedSupermarketFilter ?? _detectedSupermarket?['name'] ?? CommunityPriceService.defaultStoreName);
        final lat = (_detectedSupermarket?['latitude'] as num?)?.toDouble() ?? 
            (market == CommunityPriceService.defaultStoreName ? CommunityPriceService.defaultStoreLat : null);
        final lng = (_detectedSupermarket?['longitude'] as num?)?.toDouble() ?? 
            (market == CommunityPriceService.defaultStoreName ? CommunityPriceService.defaultStoreLng : null);

        CommunityPriceService.instance.publishPrice(
          productName: updatedItem.name,
          price: updatedItem.unitPrice,
          supermarketName: market,
          category: updatedItem.category,
          unit: updatedItem.isKg ? 'kg' : 'un',
          latitude: lat,
          longitude: lng,
          submittedBy: _activeUserDisplayName,
          verifiedReceipt: false,
          createdAt: DatabaseHelper.parseDateFromMonthTitle(month),
        ).catchError((_) => false);
      }
      
      // Notifica outros dispositivos sincronizados via peer-sync em tempo real
      getSyncIdForMonth(month).then((sid) {
        if (sid != null && sid.isNotEmpty) {
          SharedListSyncService.instance.publishAction(
            syncId: sid,
            action: 'update',
            data: {
              'name': updatedItem.name,
              'barcode': updatedItem.barcode,
              'quantity': updatedItem.quantity,
              'unitPrice': updatedItem.unitPrice,
              'category': updatedItem.category,
              'isKg': updatedItem.isKg,
              'isBought': updatedItem.isBought,
            },
          );
        }
      });

      _enqueueOperation('sync_items', month, {});
    }
  }

  /// Mescla itens escaneados de uma nota fiscal (NFC-e / OCR) na lista ativa de forma atômica:
  /// - Sobrepõe itens equivalentes (por código de barras, nome exato ou correspondência inteligente)
  /// - Preserva e enriquece os códigos de barras dos itens
  /// - Acrescenta apenas os itens que faltam na lista
  Future<ReceiptMergeResult> mergeReceiptItems(
    List<Item> receiptItems, {
    String? storeName,
    Map<int, int?>? manualCartIndexByReceiptPos,
  }) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month) || receiptItems.isEmpty) {
      return const ReceiptMergeResult(addedCount: 0, updatedCount: 0);
    }

    final matchResult = ReceiptItemMatcher.matchItems(
      receiptItems: receiptItems,
      cartItems: _items,
      barcodeNameResolver: (bc) => findProductByBarcode(bc)?['name'] as String?,
      manualCartIndexByReceiptPos: manualCartIndexByReceiptPos,
    );

    final String? cleanStore = (storeName != null && storeName.trim().isNotEmpty)
        ? storeName.trim()
        : (_selectedSupermarketFilter ?? _detectedSupermarket?['name']);

    int updatedCount = 0;
    int addedCount = 0;
    int preservedBarcodesCount = 0;
    final Set<int> updatedCartPositions = {};
    final List<Item> touchedItems = [];
    final List<Item> newlyAddedUnmatched = [];
    final List<Item> updatedItemsForPeerSync = [];
    final List<Item> addedItemsForPeerSync = [];

    for (int rIdx = 0; rIdx < receiptItems.length; rIdx++) {
      final rItem = receiptItems[rIdx];
      final cartPos = matchResult.receiptToCartIndex[rIdx];
      final String? resolvedStore = (rItem.supermarket != null && rItem.supermarket!.trim().isNotEmpty)
          ? rItem.supermarket!.trim()
          : cleanStore;

      if (cartPos != null && cartPos >= 0 && cartPos < _items.length) {
        final existing = _items[cartPos];
        final bool isAdditionalLine =
            matchResult.additionalLineReceiptIndexes.contains(rIdx) ||
            updatedCartPositions.contains(cartPos);

        final String? existingBc = Item.parseBarcode(existing.barcode);
        final String? receiptBc = Item.parseBarcode(rItem.barcode);
        final String? effectiveBc = existingBc ??
            receiptBc ??
            findBarcodeForProductName(existing.name) ??
            findBarcodeForProductName(rItem.name);

        if (effectiveBc != null && effectiveBc.isNotEmpty) {
          preservedBarcodesCount++;
        }

        final double mergedQty = isAdditionalLine
            ? (existing.quantity + (rItem.quantity > 0 ? rItem.quantity : 1.0))
            : (rItem.quantity > 0 ? rItem.quantity : existing.quantity);

        final double mergedPrice = rItem.unitPrice > 0 ? rItem.unitPrice : existing.unitPrice;
        final String mergedCategory = (existing.category.isNotEmpty && existing.category != 'Outros')
            ? existing.category
            : (rItem.category.isNotEmpty ? rItem.category : 'Outros');

        final updated = existing.copyWith(
          quantity: mergedQty,
          unitPrice: mergedPrice,
          isBought: true,
          isKg: existing.isKg || rItem.isKg,
          category: mergedCategory,
          barcode: effectiveBc,
          supermarket: resolvedStore ?? existing.supermarket,
        );

        _items[cartPos] = updated;
        touchedItems.add(updated);
        updatedItemsForPeerSync.add(updated);
        if (updatedCartPositions.add(cartPos)) {
          updatedCount++;
        }
      } else {
        final duplicateIdx = newlyAddedUnmatched.indexWhere(
          (pending) => ReceiptItemMatcher.areSameReceiptProduct(pending, rItem),
        );
        if (duplicateIdx != -1) {
          final prev = newlyAddedUnmatched[duplicateIdx];
          final combinedBc = Item.parseBarcode(prev.barcode) ??
              Item.parseBarcode(rItem.barcode) ??
              findBarcodeForProductName(rItem.name);
          newlyAddedUnmatched[duplicateIdx] = prev.copyWith(
            quantity: prev.quantity + (rItem.quantity > 0 ? rItem.quantity : 1.0),
            unitPrice: rItem.unitPrice > 0 ? rItem.unitPrice : prev.unitPrice,
            isKg: prev.isKg || rItem.isKg,
            barcode: combinedBc,
            supermarket: resolvedStore ?? prev.supermarket,
          );
        } else {
          final effectiveBc = Item.parseBarcode(rItem.barcode) ?? findBarcodeForProductName(rItem.name);
          if (effectiveBc != null && effectiveBc.isNotEmpty) {
            preservedBarcodesCount++;
          }
          newlyAddedUnmatched.add(Item(
            name: rItem.name,
            quantity: rItem.quantity > 0 ? rItem.quantity : 1.0,
            unitPrice: rItem.unitPrice,
            isKg: rItem.isKg,
            category: rItem.category.isNotEmpty ? rItem.category : suggestCategoryForName(rItem.name),
            isBought: true,
            barcode: effectiveBc,
            supermarket: resolvedStore,
          ));
        }
      }
    }

    if (newlyAddedUnmatched.isNotEmpty) {
      _items.addAll(newlyAddedUnmatched);
      addedCount = newlyAddedUnmatched.length;
      touchedItems.addAll(newlyAddedUnmatched);
      addedItemsForPeerSync.addAll(newlyAddedUnmatched);
    }

    for (int i = 0; i < _items.length; i++) {
      _items[i] = _items[i].copyWith(index: i + 7);
    }

    _bumpLocalMutation(month);
    _itemsCache[month] = List.from(_items);
    _rememberBarcodesFromList(touchedItems);
    _updateLocalMetrics(checkBudget: true);

    final prefs = await SharedPreferences.getInstance();
    _updatePriceHistoryWithItemList(_items, month, prefs);
    _safeNotify();

    await _clearDeletedItems(month, touchedItems);
    await _persistItemsLocal(month, _items, contextLabel: 'mesclagem de nota fiscal');

    getSyncIdForMonth(month).then((sid) {
      if (sid != null && sid.isNotEmpty) {
        for (final it in updatedItemsForPeerSync) {
          SharedListSyncService.instance.publishAction(
            syncId: sid,
            action: 'update',
            data: {
              'name': it.name,
              'barcode': it.barcode,
              'quantity': it.quantity,
              'unitPrice': it.unitPrice,
              'category': it.category,
              'isKg': it.isKg,
              'isBought': it.isBought,
            },
          );
        }
        for (final it in addedItemsForPeerSync) {
          SharedListSyncService.instance.publishAction(
            syncId: sid,
            action: 'add',
            data: {
              'name': it.name,
              'quantity': it.quantity,
              'unitPrice': it.unitPrice,
              'category': it.category,
              'isKg': it.isKg,
              'isBought': it.isBought,
              'barcode': it.barcode,
            },
          );
        }
      }
    });

    _enqueueOperation('sync_items', month, {});
    return ReceiptMergeResult(
      addedCount: addedCount,
      updatedCount: updatedCount,
      preservedBarcodesCount: preservedBarcodesCount,
    );
  }

  Future<void> removeItemObject(Item targetItem) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) {
      debugPrint('Erro: Tentativa de remover item de um mês finalizado.');
      return;
    }

    int targetPos = _items.indexWhere((it) => identical(it, targetItem));
    if (targetPos == -1 && targetItem.index != null) {
      final normTarget = Utils.normalize(targetItem.name);
      targetPos = _items.indexWhere(
        (it) => it.index == targetItem.index && Utils.normalize(it.name) == normTarget,
      );
    }
    if (targetPos == -1) {
      final normTarget = Utils.normalize(targetItem.name);
      targetPos = _items.indexWhere((it) => Utils.normalize(it.name) == normTarget);
    }
    if (targetPos == -1) return;

    await _removeItemsAtPositions(month, [targetPos]);
  }

  Future<void> removeItem(int index) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) {
      debugPrint('Erro: Tentativa de remover item de um mês finalizado.');
      return;
    }
    final targetPos = _items.indexWhere((it) => it.index == index);
    if (targetPos == -1) return;

    await _removeItemsAtPositions(month, [targetPos]);
  }

  Future<void> _removeItemsAtPositions(String month, List<int> positions) async {
    final posSet = positions.toSet();
    final removedList = <Item>[];
    for (int i = 0; i < _items.length; i++) {
      if (posSet.contains(i)) {
        removedList.add(_items[i]);
      }
    }
    if (removedList.isEmpty) return;

    _items = [
      for (int i = 0; i < _items.length; i++)
        if (!posSet.contains(i)) _items[i],
    ];

    for (var i = 0; i < _items.length; i++) {
      _items[i] = _items[i].copyWith(index: i + 7);
    }

    _bumpLocalMutation(month);
    _itemsCache[month] = List.from(_items);
    _updateLocalMetrics(checkBudget: true);
    _prunePriceHistoryForDeletedItems(month, removedList);
    _safeNotify();

    await _markItemsDeleted(month, removedList);
    await _persistItemsLocal(month, _items, contextLabel: 'remoção de item(ns)');

    getSyncIdForMonth(month).then((sid) {
      if (sid != null && sid.isNotEmpty) {
        for (final it in removedList) {
          SharedListSyncService.instance.publishAction(
            syncId: sid,
            action: 'remove',
            data: {
              'name': it.name,
              'barcode': it.barcode,
            },
          );
        }
      }
    });

    _enqueueOperation('sync_items', month, {});
  }

  /// Remove múltiplos itens de uma só vez, evitando perda de índices e reindexações parciais
  Future<void> removeMultipleItems(List<Item> itemsToRemove) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) {
      debugPrint('Erro: Tentativa de remover itens de um mês finalizado.');
      return;
    }
    if (itemsToRemove.isEmpty) return;

    final toRemoveIndexes = itemsToRemove.map((it) => it.index).whereType<int>().toSet();
    final toRemoveNames = itemsToRemove.map((it) => it.name.trim().toLowerCase()).toSet();

    final positions = <int>[];
    for (int i = 0; i < _items.length; i++) {
      final it = _items[i];
      final matchesObject = itemsToRemove.any((target) => identical(it, target));
      final matchesIndex = it.index != null && toRemoveIndexes.contains(it.index);
      final matchesName = toRemoveNames.contains(it.name.trim().toLowerCase());
      if (matchesObject || matchesIndex || (toRemoveIndexes.isEmpty && matchesName)) {
        positions.add(i);
      }
    }

    await _removeItemsAtPositions(month, positions);
  }

  /// Restaura um item previamente excluído (usado pela ação "Desfazer" do swipe lateral)
  Future<void> restoreItem(Item item, {int? atIndex}) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) {
      debugPrint('Erro: Tentativa de restaurar item em um mês finalizado.');
      return;
    }

    if (atIndex != null && atIndex >= 0 && atIndex <= _items.length) {
      _items.insert(atIndex, item);
    } else {
      _items.add(item);
    }

    // Reindexa ordenadamente
    for (var i = 0; i < _items.length; i++) {
      _items[i] = _items[i].copyWith(index: i + 7);
    }

    _bumpLocalMutation(month);
    _itemsCache[month] = List.from(_items);
    _rememberBarcode(item.name, item.barcode);
    _updateLocalMetrics(checkBudget: true);
    _safeNotify();

    final prefs = await SharedPreferences.getInstance();
    _addOrUpdatePriceHistoryCache(item, month, prefs);

    await _clearDeletedItems(month, [item]);
    await _persistItemsLocal(month, _items, contextLabel: 'item restaurado');

    // Notifica peer sync em tempo real
    getSyncIdForMonth(month).then((sid) {
      if (sid != null && sid.isNotEmpty) {
        SharedListSyncService.instance.publishAction(
          syncId: sid,
          action: 'add',
          data: {
            'name': item.name,
            'quantity': item.quantity,
            'unitPrice': item.unitPrice,
            'isKg': item.isKg,
            'category': item.category,
            'isBought': item.isBought,
            'barcode': item.barcode,
            'supermarket': item.supermarket,
          },
        );
      }
    });

    _enqueueOperation('sync_items', month, {});
  }

  /// Restaura múltiplos itens previamente excluídos (ação "Desfazer" de lote)
  Future<void> restoreMultipleItems(List<Item> itemsToRestore) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) {
      debugPrint('Erro: Tentativa de restaurar itens em um mês finalizado.');
      return;
    }
    if (itemsToRestore.isEmpty) return;

    _items.addAll(itemsToRestore);

    // Reindexa ordenadamente
    for (var i = 0; i < _items.length; i++) {
      _items[i] = _items[i].copyWith(index: i + 7);
    }

    _bumpLocalMutation(month);
    _itemsCache[month] = List.from(_items);
    _rememberBarcodesFromList(itemsToRestore);
    _updateLocalMetrics(checkBudget: true);
    _safeNotify();

    final prefs = await SharedPreferences.getInstance();
    _updatePriceHistoryWithItemList(itemsToRestore, month, prefs);

    await _clearDeletedItems(month, itemsToRestore);
    await _persistItemsLocal(month, _items, contextLabel: 'múltiplos itens restaurados');

    // Notifica peer sync em tempo real
    getSyncIdForMonth(month).then((sid) {
      if (sid != null && sid.isNotEmpty) {
        for (var item in itemsToRestore) {
          SharedListSyncService.instance.publishAction(
            syncId: sid,
            action: 'add',
            data: {
              'name': item.name,
              'quantity': item.quantity,
              'unitPrice': item.unitPrice,
              'isKg': item.isKg,
              'category': item.category,
              'isBought': item.isBought,
              'barcode': item.barcode,
              'supermarket': item.supermarket,
            },
          );
        }
      }
    });

    _enqueueOperation('sync_items', month, {});
  }

  /// Define status comprado/não comprado em lote
  Future<void> batchSetBought(List<Item> targetItems, bool isBought) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) return;
    if (targetItems.isEmpty) return;

    final targetIndexes = targetItems.map((e) => e.index).whereType<int>().toSet();
    final targetNames = targetItems.map((e) => e.name.trim().toLowerCase()).toSet();

    final prefs = await SharedPreferences.getInstance();

    for (var it in _items) {
      final match = (it.index != null && targetIndexes.contains(it.index)) ||
          targetNames.contains(it.name.trim().toLowerCase());
      if (match && it.isBought != isBought) {
        it.isBought = isBought;
        if (isBought) {
          _addOrUpdatePriceHistoryCache(it, month, prefs);
        }
      }
    }

    _updateLocalMetrics(checkBudget: true);
    _bumpLocalMutation(month);
    _itemsCache[month] = List.from(_items);
    _safeNotify();

    await _persistItemsLocal(month, _items, contextLabel: 'status em lote');

    getSyncIdForMonth(month).then((sid) {
      if (sid != null && sid.isNotEmpty) {
        for (var it in targetItems) {
          SharedListSyncService.instance.publishAction(
            syncId: sid,
            action: 'toggle',
            data: {
              'name': it.name,
              'barcode': it.barcode,
            },
          );
        }
      }
    });

    _enqueueOperation('sync_items', month, {});
  }

  /// Remove todos os itens já comprados e retorna a lista removida para permitir 'Desfazer'
  Future<List<Item>> clearBoughtItems() async {
    final bought = _items.where((it) => it.isBought).toList();
    if (bought.isNotEmpty) {
      await removeMultipleItems(bought);
    }
    return bought;
  }

  /// Desmarca todos os itens comprados da lista
  Future<void> uncheckAllItems() async {
    final bought = _items.where((it) => it.isBought).toList();
    if (bought.isNotEmpty) {
      await batchSetBought(bought, false);
    }
  }

  /// Atualiza o supermercado de múltiplos itens de uma vez
  Future<void> batchUpdateSupermarket(List<Item> targetItems, String? supermarket) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) return;
    if (targetItems.isEmpty) return;

    final targetIndexes = targetItems.map((e) => e.index).whereType<int>().toSet();
    final targetNames = targetItems.map((e) => e.name.trim().toLowerCase()).toSet();

    for (var it in _items) {
      final match = (it.index != null && targetIndexes.contains(it.index)) ||
          targetNames.contains(it.name.trim().toLowerCase());
      if (match) {
        it.supermarket = (supermarket != null && supermarket.trim().isNotEmpty)
            ? supermarket.trim()
            : null;
      }
    }

    _bumpLocalMutation(month);
    _itemsCache[month] = List.from(_items);
    _safeNotify();

    await _persistItemsLocal(month, _items, contextLabel: 'supermercado em lote');

    _enqueueOperation('sync_items', month, {});
  }

  /// Move múltiplos itens da lista atual para outro mês/lista
  Future<void> moveItemsToMonth(List<Item> targetItems, String destinationMonth) async {
    await initialization;
    final currentMonth = _service.currentMonthTitle;
    if (destinationMonth == currentMonth) return;
    if (targetItems.isEmpty) return;

    // 1. Carrega itens do mês de destino
    List<Item> destItems = [];
    if (_itemsCache.containsKey(destinationMonth)) {
      destItems = List<Item>.from(_itemsCache[destinationMonth]!);
    } else {
      destItems = await _dbHelper.getItems(destinationMonth);
    }

    // 2. Prepara novos itens para o destino (desmarcados como não comprados por padrão ao mover)
    final movedItems = targetItems.map((it) {
      return Item(
        name: it.name,
        quantity: it.quantity,
        unitPrice: it.unitPrice,
        isKg: it.isKg,
        category: it.category,
        isBought: false,
        barcode: it.barcode,
        supermarket: it.supermarket,
      );
    }).toList();

    destItems.addAll(movedItems);

    // Reindexa destino
    for (var i = 0; i < destItems.length; i++) {
      destItems[i] = Item(
        index: i + 7,
        name: destItems[i].name,
        quantity: destItems[i].quantity,
        unitPrice: destItems[i].unitPrice,
        isKg: destItems[i].isKg,
        category: destItems[i].category,
        isBought: destItems[i].isBought,
        barcode: destItems[i].barcode,
        supermarket: destItems[i].supermarket,
      );
    }

    // Salva no destino
    _bumpLocalMutation(destinationMonth);
    _itemsCache[destinationMonth] = List.from(destItems);
    await _clearDeletedItems(destinationMonth, movedItems);
    await _persistItemsLocal(destinationMonth, destItems, contextLabel: 'itens movidos');
    _enqueueOperation('sync_items', destinationMonth, {});

    // 3. Remove os itens do mês atual
    await removeMultipleItems(targetItems);
  }

  Future<void> toggleBought(Item item) async {
    await initialization;
    final month = _service.currentMonthTitle;
    if (isMonthFinalized(month)) {
      debugPrint('Erro: Tentativa de marcar item como comprado em um mês finalizado.');
      return;
    }
    item.isBought = !item.isBought;
    _bumpLocalMutation(month);
    _itemsCache[month] = List.from(_items);
    _updateLocalMetrics(triggerItem: item, checkBudget: true);
    _safeNotify();
    
    final prefs = await SharedPreferences.getInstance();
    if (item.isBought) {
      _addOrUpdatePriceHistoryCache(item, month, prefs);
    }
    
    await _persistItemsLocal(month, _items, contextLabel: 'status comprado');
    
    // Notifica outros dispositivos sincronizados via peer-sync em tempo real
    getSyncIdForMonth(month).then((sid) {
      if (sid != null && sid.isNotEmpty) {
        SharedListSyncService.instance.publishAction(
          syncId: sid,
          action: 'toggle',
          data: {
            'name': item.name,
            'barcode': item.barcode,
            'isBought': item.isBought,
          },
        );
      }
    });

    _enqueueOperation('sync_items', month, {});
  }

  Map<String, double>? getCachedSummaryForMonth(String month) {
    return _cachedSummary[month];
  }

  void _mergePriceHistory(Map<String, List<Map<String, dynamic>>> sourceHistory) {
    for (var entry in sourceHistory.entries) {
      final normalized = entry.key;
      final sourceList = entry.value;
      final targetList = _priceHistoryCache.putIfAbsent(normalized, () => []);
      for (var sourceItem in sourceList) {
        final month = sourceItem['month'] as String? ?? '';
        final existingIdx = targetList.indexWhere((e) => e['month'] == month);
        if (existingIdx != -1) {
          final existing = targetList[existingIdx];
          final cleanBc = Item.parseBarcode(sourceItem['barcode'] as String? ?? '') ?? '';
          final existingBc = Item.parseBarcode(existing['barcode'] as String? ?? '') ?? '';
          final price = (sourceItem['price'] as num?)?.toDouble() ?? 0.0;
          final existingPrice = (existing['price'] as num?)?.toDouble() ?? 0.0;

          if (existingBc.isEmpty && cleanBc.isNotEmpty) {
            existing['barcode'] = cleanBc;
          }
          if (existingPrice <= 0 && price > 0) {
            existing['price'] = price;
          }
          if ((existing['name'] as String? ?? '').isEmpty && (sourceItem['name'] as String? ?? '').isNotEmpty) {
            existing['name'] = sourceItem['name'];
          }
          _indexEntryByBarcode(existing);
        } else {
          final copy = Map<String, dynamic>.from(sourceItem);
          targetList.add(copy);
          _indexEntryByBarcode(copy);
        }
      }
    }
    _badgeInfoCache.clear();
  }

  void _indexEntryByBarcode(Map<String, dynamic> entry) {
    final bc = Item.parseBarcode(entry['barcode'] as String? ?? '');
    final name = entry['name'] as String? ?? '';
    if (bc != null && bc.isNotEmpty) {
      if (name.isNotEmpty) {
        _nameToBarcodeCache[Utils.normalize(name)] = bc;
      }
      final list = _barcodeToHistoryCache.putIfAbsent(bc, () => []);
      final month = entry['month'] as String? ?? '';
      final existingIdx = list.indexWhere((e) => e['month'] == month);
      if (existingIdx != -1) {
        list[existingIdx] = entry;
      } else {
        list.add(entry);
      }
    }
  }

  void _rebuildBarcodeIndex() {
    _barcodeToHistoryCache.clear();
    _nameToBarcodeCache.clear();
    for (var list in _priceHistoryCache.values) {
      for (var entry in list) {
        _indexEntryByBarcode(entry);
      }
    }
    for (var it in _items) {
      final bc = Item.parseBarcode(it.barcode);
      if (bc != null && bc.isNotEmpty) {
        _nameToBarcodeCache[Utils.normalize(it.name)] = bc;
      }
    }
  }

  int _parseMonthYearComparable(String monthStr) {
    final cached = _monthComparableCache[monthStr];
    if (cached != null) return cached;

    final norm = Utils.normalize(monthStr).toLowerCase();
    int year = 0;
    final yearMatch = RegExp(r'\b(20\d\d)\b').firstMatch(norm);
    if (yearMatch != null) {
      year = int.tryParse(yearMatch.group(1)!) ?? 0;
    } else {
      final yearMatch2 = RegExp(r'/(\d{2,4})\b').firstMatch(norm);
      if (yearMatch2 != null) {
        int y = int.tryParse(yearMatch2.group(1)!) ?? 0;
        year = y < 100 ? 2000 + y : y;
      }
    }

    const monthMap = {
      'janeiro': 1, 'jan': 1,
      'fevereiro': 2, 'fev': 2,
      'marco': 3, 'mar': 3,
      'abril': 4, 'abr': 4,
      'maio': 5, 'mai': 5,
      'junho': 6, 'jun': 6,
      'julho': 7, 'jul': 7,
      'agosto': 8, 'ago': 8,
      'setembro': 9, 'set': 9,
      'outubro': 10, 'out': 10,
      'novembro': 11, 'nov': 11,
      'dezembro': 12, 'dez': 12,
    };

    int month = 0;
    for (var entry in monthMap.entries) {
      if (norm.contains(entry.key)) {
        month = entry.value;
        break;
      }
    }

    if (month == 0) {
      final numMatch = RegExp(r'\b(\d{1,2})[/.-]').firstMatch(norm);
      if (numMatch != null) {
        final m = int.tryParse(numMatch.group(1)!) ?? 0;
        if (m >= 1 && m <= 12) month = m;
      }
    }

    // Se encontrou o mês mas não o ano, assume o ano atual
    if (year == 0 && month > 0) {
      year = DateTime.now().year;
    }

    final int res = (year > 0 && month > 0) ? (year * 100 + month) : 0;

    _monthComparableCache[monthStr] = res;
    return res;
  }

  void _scheduleSavePriceHistory() {
    _hasPendingPriceHistorySave = true;
    _savePriceHistoryTimer?.cancel();
    _savePriceHistoryTimer = Timer(const Duration(seconds: 2), () async {
      try {
        _hasPendingPriceHistorySave = false;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('cache_price_history_v2_$_userPrefsPrefix', jsonEncode(_priceHistoryCache));
      } catch (e) {
        debugPrint('Erro ao salvar cache de histórico de preços: $e');
      }
    });
  }

  void _addOrUpdatePriceHistoryEntry(Item item, String month) {
    if (item.name.trim().isEmpty) return;
    final normalized = Utils.normalize(item.name);
    
    final history = _priceHistoryCache.putIfAbsent(normalized, () => []);
    
    final existingIdx = history.indexWhere((entry) => entry['month'] == month);
    final cleanBarcode = Item.parseBarcode(item.barcode) ?? '';
    final entryData = {
      'name': item.name.trim(),
      'month': month,
      'price': item.unitPrice,
      'category': item.category,
      'barcode': cleanBarcode,
      'supermarket': item.supermarket,
    };
    if (existingIdx != -1) {
      if ((entryData['barcode'] as String).isEmpty && (history[existingIdx]['barcode'] as String? ?? '').isNotEmpty) {
        entryData['barcode'] = history[existingIdx]['barcode'];
      }
      if (entryData['price'] == 0 && (history[existingIdx]['price'] as num? ?? 0) > 0) {
        entryData['price'] = history[existingIdx]['price'];
      }
      if (entryData['supermarket'] == null && history[existingIdx]['supermarket'] != null) {
        entryData['supermarket'] = history[existingIdx]['supermarket'];
      }
      history[existingIdx] = entryData;
      _indexEntryByBarcode(entryData);
    } else {
      history.add(entryData);
      _indexEntryByBarcode(entryData);
    }
  }

  void _invalidateBadgeCacheForItem(String name) {
    _badgeInfoCache.removeWhere((key, _) => key.startsWith('${name}_'));
  }

  void _addOrUpdatePriceHistoryCache(Item item, String month, [SharedPreferences? prefs]) {
    _addOrUpdatePriceHistoryEntry(item, month);
    _invalidateBadgeCacheForItem(item.name);
    _scheduleSavePriceHistory();
  }

  void _updatePriceHistoryWithItemList(List<Item> itemsList, String monthTitle, [SharedPreferences? prefs]) {
    bool hasUpdates = false;
    for (var it in itemsList) {
      if (it.name.trim().isNotEmpty && (it.unitPrice > 0 || (it.barcode != null && it.barcode!.trim().isNotEmpty))) {
        _addOrUpdatePriceHistoryEntry(it, monthTitle);
        hasUpdates = true;
      }
    }
    if (hasUpdates) {
      _badgeInfoCache.clear();
      _scheduleSavePriceHistory();
    }
  }

  Future<void> _loadFullPriceHistory({bool force = false}) async {
    final prefs = await SharedPreferences.getInstance();
    
    // 1. Carrega do SharedPreferences em memória rapidamente
    if (_priceHistoryCache.isEmpty) {
      final cachedJson = prefs.getString('cache_price_history_v2_$_userPrefsPrefix');
      if (cachedJson != null) {
        try {
          final Map<String, dynamic> decoded = jsonDecode(cachedJson);
          _priceHistoryCache = decoded.map((key, value) {
            final list = (value as List).map((item) => Map<String, dynamic>.from(item)).toList();
            return MapEntry(key, list);
          });
          _rebuildBarcodeIndex();
          _safeNotify();
        } catch (e) {
          debugPrint('Erro ao decodificar cache de histórico de preços: $e');
        }
      }
    }

    // 2. Carrega do banco SQLite local e mescla (garante dados locais offline instantâneos)
    try {
      final sqliteHistory = await _dbHelper.getAllPriceHistory();
      if (sqliteHistory.isNotEmpty) {
        _mergePriceHistory(sqliteHistory);
        _rebuildBarcodeIndex();
        _safeNotify();
      }
    } catch (e) {
      debugPrint('Erro ao carregar histórico de preços do SQLite: $e');
    }

    if (!isSyncEnabled) {
      debugPrint('Sincronização desativada para a conta atual. Histórico carregado a partir do SQLite local.');
      return;
    }

    // Throttle de 5 minutos para consulta da nuvem, a menos que seja forçado
    if (!force && _lastPriceHistoryCloudSync != null && DateTime.now().difference(_lastPriceHistoryCloudSync!).inMinutes < 5) {
      return;
    }

    _syncPriceHistoryCloudBackground(force: force);
  }

  void _syncPriceHistoryCloudBackground({bool force = false}) async {
    if (!isSyncEnabled || _isPreFetchingStats) return;
    _isPreFetchingStats = true;
    _safeNotify();
    try {
      final freshHistory = await _service.getFullPriceHistory();
      if (freshHistory.isNotEmpty) {
        _mergePriceHistory(freshHistory);
        _rebuildBarcodeIndex();
        _lastPriceHistoryCloudSync = DateTime.now();
        _scheduleSavePriceHistory();
        _fillMissingBarcodesInCurrentItems();
      }
      _lastSyncError = null;
    } catch (e) {
      final errStr = e.toString();
      final cleanErr = (errStr.contains('<!DOCTYPE html>') || errStr.toLowerCase().contains('<html'))
          ? 'FormatException: Resposta HTML inválida do Sheets API (portal captivo ou erro do servidor)'
          : errStr;
      debugPrint('Erro ao buscar histórico de preços da nuvem: $cleanErr');
      _lastSyncError = cleanErr;
    } finally {
      _isPreFetchingStats = false;
      _safeNotify();
    }
  }

  Future<void> loadFullPriceHistory({bool force = false}) async {
    await initialization;
    await _loadFullPriceHistory(force: force);
  }

  /// Retorna o histórico de preços completo para um produto, combinando busca por nome e código de barras
  List<Map<String, dynamic>> getPriceHistorySync(String itemName, {String? barcode, bool sorted = false}) {
    if (itemName.trim().isEmpty && (barcode == null || barcode.trim().isEmpty)) {
      return [];
    }

    final normalizedName = Utils.normalize(itemName);
    final cleanBarcode = Item.parseBarcode(barcode) ?? (barcode != null ? barcode.trim() : '');

    final List<Map<String, dynamic>> matchedEntries = [];

    // 1. Busca pelo nome normalizado em O(1)
    if (normalizedName.isNotEmpty && _priceHistoryCache.containsKey(normalizedName)) {
      matchedEntries.addAll(_priceHistoryCache[normalizedName]!);
    }

    // 2. Identifica o barcode caso não tenha sido explicitamente fornecido
    String effectiveBarcode = cleanBarcode;
    if (effectiveBarcode.isEmpty && normalizedName.isNotEmpty) {
      final foundBc = findBarcodeForProductName(itemName);
      if (foundBc != null && foundBc.isNotEmpty) {
        effectiveBarcode = foundBc;
      }
    }

    // 3. Busca por código de barras em O(1) através do índice reverso
    if (effectiveBarcode.isNotEmpty && _barcodeToHistoryCache.containsKey(effectiveBarcode)) {
      matchedEntries.addAll(_barcodeToHistoryCache[effectiveBarcode]!);
    }

    if (matchedEntries.isEmpty) return [];

    // 4. Deduplica por mês preservando preço positivo e barcode
    final Map<String, Map<String, dynamic>> byMonth = {};
    for (var entry in matchedEntries) {
      final month = entry['month'] as String? ?? '';
      if (month.isEmpty) continue;

      final normMonth = Utils.normalize(month);
      if (!byMonth.containsKey(normMonth)) {
        byMonth[normMonth] = Map<String, dynamic>.from(entry);
      } else {
        final existing = byMonth[normMonth]!;
        final price = (entry['price'] as num?)?.toDouble() ?? 0.0;
        final existingPrice = (existing['price'] as num?)?.toDouble() ?? 0.0;
        if (existingPrice <= 0 && price > 0) {
          existing['price'] = price;
        }
        final bc = Item.parseBarcode(entry['barcode'] as String? ?? '') ?? '';
        if ((existing['barcode'] as String? ?? '').isEmpty && bc.isNotEmpty) {
          existing['barcode'] = bc;
        }
      }
    }

    final result = byMonth.values.toList();

    // 5. Ordena cronologicamente apenas se solicitado (ex: visualização no modal de histórico)
    if (sorted && result.length > 1) {
      result.sort((a, b) {
        final keyA = _parseMonthYearComparable(a['month'] as String? ?? '');
        final keyB = _parseMonthYearComparable(b['month'] as String? ?? '');
        return keyA.compareTo(keyB);
      });
    }

    return result;
  }

  /// Retorna o status ("Caro", "Barato", "Na Média", "Histórico", "Novo") e cor do badge para um item
  Map<String, dynamic> getPriceBadgeInfo(Item item) {
    final cacheKey = '${item.name}_${item.barcode}_${item.unitPrice}_$currentMonth';
    final cached = _badgeInfoCache[cacheKey];
    if (cached != null) return cached;

    final history = getPriceHistorySync(item.name, barcode: item.barcode, sorted: false);
    if (history.isEmpty) {
      final res = {'status': 'Novo', 'color': Colors.blueGrey, 'history': history};
      _badgeInfoCache[cacheKey] = res;
      return res;
    }

    // Considera apenas outros meses com preço positivo para comparação
    final currentNorm = Utils.normalize(currentMonth);
    final otherEntries = history.where((h) {
      final mNorm = Utils.normalize(h['month'] as String? ?? '');
      final p = (h['price'] as num?)?.toDouble() ?? 0.0;
      return mNorm != currentNorm && p > 0;
    }).toList();

    final comparisonEntries = otherEntries.isNotEmpty 
        ? otherEntries 
        : history.where((h) => ((h['price'] as num?)?.toDouble() ?? 0.0) > 0).toList();

    if (comparisonEntries.isEmpty) {
      final res = {'status': 'Novo', 'color': Colors.blueGrey, 'history': history};
      _badgeInfoCache[cacheKey] = res;
      return res;
    }

    double sum = 0;
    int count = 0;
    for (var h in comparisonEntries) {
      final p = (h['price'] as num?)?.toDouble() ?? 0.0;
      if (p > 0) {
        sum += p;
        count++;
      }
    }

    Map<String, dynamic> res;
    if (count == 0 || item.unitPrice <= 0) {
      if (count > 0 && item.unitPrice <= 0) {
        res = {'status': 'Histórico', 'color': Colors.blueGrey, 'history': history};
      } else {
        res = {'status': 'Novo', 'color': Colors.blueGrey, 'history': history};
      }
    } else {
      final avg = sum / count;
      if (item.unitPrice > avg * 1.1) {
        res = {'status': 'Caro', 'color': Colors.redAccent, 'history': history};
      } else if (item.unitPrice < avg * 0.9) {
        res = {'status': 'Barato', 'color': Colors.green, 'history': history};
      } else {
        res = {'status': 'Na Média', 'color': Colors.green, 'history': history};
      }
    }

    _badgeInfoCache[cacheKey] = res;
    return res;
  }

  Future<Map<String, Map<String, double>>> _getAllMonthsSummary({bool force = false}) async {
    if (!isSyncEnabled) return _cachedSummary;
    if (!force && _lastSummarySync != null && DateTime.now().difference(_lastSummarySync!).inMinutes < 5) {
      return _cachedSummary;
    }

    if (!_isSyncQueueLoaded) {
      await loadSyncQueue();
    }

    _isSyncingSummaries = true;
    _lastSummarySync = DateTime.now();
    try {
      final summaries = await _service.getBatchSummaries(_months);
      for (var entry in summaries.entries) {
        final m = entry.key;
        final s = entry.value;
        final localSummary = _cachedSummary[m];
        final bool hasPending = _syncQueue.any((op) => op.month == m) || _dirtyMonths.contains(m);
        final bool cloudEmptyVsLocal = (localSummary?['totalItems'] ?? 0.0) > 0 && (s['totalItems'] ?? 0.0) <= 0;
        if (!hasPending && !cloudEmptyVsLocal) {
          _updateCacheForMonth(m, s);
        } else {
          debugPrint('Sync de resumo evitado para o mês $m no lote: pendência local ou nuvem vazia.');
        }
      }
      _lastSyncError = null;
      _safeNotify();
    } catch (e) {
      final errStr = e.toString();
      final cleanErr = (errStr.contains('<!DOCTYPE html>') || errStr.toLowerCase().contains('<html'))
          ? 'FormatException: Resposta HTML inválida do Sheets API (portal captivo ou erro do servidor)'
          : errStr;
      debugPrint('Erro ao obter resumos dos meses: $cleanErr');
      _lastSyncError = cleanErr;
      _safeNotify();
    } finally {
      _isSyncingSummaries = false;
    }
    return _cachedSummary;
  }

  Future<Map<String, Map<String, double>>> getAllMonthsSummary({bool force = false}) async {
    await initialization;
    return _getAllMonthsSummary(force: force);
  }

  Map<String, bool> _animationSettings = {'list_animations': true, 'gauge_animations': true, 'chart_animations': true, 'enable_notifications': true};
  Map<String, bool> get animationSettings => _animationSettings;
  double _defaultBudget = 0.0;
  double get defaultBudget => _defaultBudget;

  Future<void> loadAnimationSettings() async {
    final prefs = await SharedPreferences.getInstance();
    _animationSettings = {
      'list_animations': prefs.getBool('anim_list') ?? true,
      'gauge_animations': prefs.getBool('anim_gauge') ?? true,
      'chart_animations': prefs.getBool('anim_chart') ?? true,
      'enable_notifications': prefs.getBool('enable_notifications') ?? true,
    };
    _defaultBudget = prefs.getDouble('settings_default_budget_$_userPrefsPrefix') ?? 0.0;
    _safeNotify();
  }

  Future<void> updateAnimationSetting(String key, bool value) async {
    _animationSettings[key] = value;
    final prefs = await SharedPreferences.getInstance();
    final map = {'list_animations': 'anim_list', 'gauge_animations': 'anim_gauge', 'chart_animations': 'anim_chart', 'enable_notifications': 'enable_notifications'};
    if (map.containsKey(key)) await prefs.setBool(map[key]!, value);
    if (key == 'enable_notifications') {
      if (!value) {
        _notificationService.cancelAll();
      } else {
        await _notificationService.requestPermissions();
        _updateNotification();
      }
    }
    _safeNotify();
  }

  Future<void> updateDefaultBudget(double value) async {
    _defaultBudget = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('settings_default_budget_$_userPrefsPrefix', value);
    _safeNotify();
  }

  Future<void> clearAllCache() async {
    final prefs = await SharedPreferences.getInstance();
    
    // Limpeza profunda das SharedPreferences para chaves de dados do usuário ativo
    final keysToRemove = [
      'essential_items_$_userPrefsPrefix',
      'settings_default_budget_$_userPrefsPrefix',
      'cache_price_history_v2_$_userPrefsPrefix',
      'dashboard_card_order_$_userPrefsPrefix',
      _dirtyMonthsPrefsKey,
    ];
    for (var key in keysToRemove) {
      await prefs.remove(key);
    }
    
    // Reset the Sheets Service internal ID to prevent data leak between users
    _service.reset();

    try {
      await _dbHelper.clearAll();
    } catch (e) {
      debugPrint('Erro ao limpar SQLite: $e');
    }

    // Reset das variáveis locais e de sincronização
    _syncQueue.clear();
    _activeItemsSync.clear();
    _lastItemsSync.clear();
    _isProcessingQueue = false;
    _isSyncQueueLoaded = false;
    _lastDashboardUpdate = null;
    _lastSummarySync = null;
    _isLoading = false;
    _isSyncingBackground = false;
    _isMonthsLoading = false;
    _isPreFetchingStats = false;
    _isSyncingSummaries = false;

    _essentialItems = [];
    _defaultBudget = 0.0;
    _cachedSummary.clear();
    _priceHistoryCache.clear();
    _barcodeToHistoryCache.clear();
    _nameToBarcodeCache.clear();
    _barcodeCatalogCache.clear();
    _deletedItemKeysCache.clear();
    _localMutationVersion.clear();
    _dirtyMonths.clear();
    _badgeInfoCache.clear();
    _itemsCache.clear();
    _items = [];
    _months = [];

    _dashboardData = {
      'budget': 0.0,
      'total': 0.0,
      'balance': 0.0,
      'totalItems': 0.0,
      'boughtItems': 0.0,
    };

    _safeNotify();
  }

  // ==========================================
  // --- Módulo: Mercados & GPS (Supermarkets) ---
  // ==========================================

  Future<void> loadSupermarkets() async {
    try {
      _supermarkets = await _dbHelper.getSupermarkets();
      _safeNotify();
    } catch (e) {
      debugPrint('Erro ao carregar supermercados: $e');
    }
  }

  Future<int> addOrUpdateSupermarket({
    required String name,
    double? latitude,
    double? longitude,
    double radiusMeters = 200.0,
    String icon = 'store',
    String colorHex = '#1E88E5',
  }) async {
    double? lat = latitude;
    double? lng = longitude;
    if (lat == null || lng == null) {
      try {
        final pos = await LocationService.instance.getCurrentPosition();
        if (pos != null) {
          lat = pos.latitude;
          lng = pos.longitude;
        }
      } catch (_) {}
    }

    final id = await _dbHelper.saveSupermarket(
      name: name,
      latitude: lat,
      longitude: lng,
      radiusMeters: radiusMeters,
      icon: icon,
      colorHex: colorHex,
    );
    await loadSupermarkets();
    return id;
  }

  Future<void> deleteSupermarket(int id) async {
    await _dbHelper.deleteSupermarket(id);
    await loadSupermarkets();
  }

  Future<void> deleteSupermarketByName(String name) async {
    await _dbHelper.deleteSupermarketByName(name);
    await loadSupermarkets();
  }

  Future<void> detectNearbySupermarket({bool notify = false}) async {
    if (_isDetectingLocation) return;
    _isDetectingLocation = true;
    if (notify) _safeNotify();

    try {
      if (_supermarkets.isEmpty) {
        await loadSupermarkets();
      }
      final position = await LocationService.instance.getCurrentPosition();
      if (position != null) {
        final found = await LocationService.instance.identifyNearbySupermarket(position, _supermarkets);
        _detectedSupermarket = found;
      } else {
        _detectedSupermarket = null;
      }
    } catch (e) {
      debugPrint('Silently ignored GPS detection error: $e');
      _detectedSupermarket = null;
    } finally {
      _isDetectingLocation = false;
      _safeNotify();
    }
  }

  void setSupermarketFilter(String? marketName) {
    _selectedSupermarketFilter = marketName;
    _safeNotify();
  }

  void clearSupermarketFilter() {
    _selectedSupermarketFilter = null;
    _safeNotify();
  }

  // ==========================================
  // --- Módulo: Metadados do Mês & Finalidade ---
  // ==========================================

  Future<void> loadMonthMetadata(String monthTitle) async {
    try {
      final details = await _dbHelper.getMonthDetails(monthTitle);
      if (details != null) {
        _currentMonthPurpose = (details['purpose'] as String?) ?? 'geral';
        final ws = details['workspace'] as String?;
        if (ws != null && ws.isNotEmpty) {
          _currentWorkspace = ws;
        }
        final capsJson = details['category_caps'] as String?;
        if (capsJson != null && capsJson.isNotEmpty) {
          final Map<String, dynamic> decoded = jsonDecode(capsJson);
          _categoryCaps = decoded.map((k, v) => MapEntry(k, (v as num).toDouble()));
        } else {
          _categoryCaps = {};
        }
      } else {
        _currentMonthPurpose = 'geral';
        _categoryCaps = {};
      }
      _safeNotify();
    } catch (e) {
      debugPrint('Erro ao carregar metadados do mês: $e');
    }
  }

  Future<void> setMonthPurpose(String monthTitle, String purpose) async {
    _currentMonthPurpose = purpose;
    await _dbHelper.updateMonthMetadata(monthTitle, purpose: purpose);
    _safeNotify();
  }

  // ==========================================
  // --- Módulo: Metas & Travas por Categoria ---
  // ==========================================

  Future<void> setCategoryCap(String monthTitle, String category, double maxAmount) async {
    _categoryCaps[category] = maxAmount;
    final jsonStr = jsonEncode(_categoryCaps);
    await _dbHelper.updateMonthMetadata(monthTitle, categoryCaps: jsonStr);
    _safeNotify();
  }

  Future<void> removeCategoryCap(String monthTitle, String category) async {
    _categoryCaps.remove(category);
    final jsonStr = jsonEncode(_categoryCaps);
    await _dbHelper.updateMonthMetadata(monthTitle, categoryCaps: jsonStr);
    _safeNotify();
  }

  /// Retorna as categorias da lista ativa que excederam o teto estipulado
  List<Map<String, dynamic>> getExceededCategoryCaps() {
    if (_categoryCaps.isEmpty || _items.isEmpty) return [];

    final Map<String, double> spentByCategory = {};
    for (var it in _items) {
      final cat = it.category.trim();
      spentByCategory[cat] = (spentByCategory[cat] ?? 0.0) + it.totalPrice;
    }

    final List<Map<String, dynamic>> exceeded = [];
    for (var entry in _categoryCaps.entries) {
      final cat = entry.key;
      final cap = entry.value;
      final spent = spentByCategory[cat] ?? 0.0;
      if (spent > cap) {
        exceeded.add({
          'category': cat,
          'cap': cap,
          'spent': spent,
          'diff': spent - cap,
        });
      }
    }
    return exceeded;
  }

  // ==========================================
  // --- Módulo: Espaço Pessoal vs Família ---
  // ==========================================

  Future<void> setWorkspace(String workspace) async {
    _currentWorkspace = workspace;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('active_workspace_$_userPrefsPrefix', workspace);
    } catch (_) {}
    try {
      final filtered = await _dbHelper.getMonthsByWorkspace(workspace);
      _months = List.from(filtered);
    } catch (e) {
      debugPrint('Erro ao carregar meses do workspace "$workspace": $e');
      _months = [];
    }
    if (_months.isNotEmpty) {
      final target = findVigentMonth(_months) ?? _months.last;
      await _switchMonth(target);
    } else {
      _items = [];
      _safeNotify();
    }
  }

  Future<void> setMonthWorkspace(String monthTitle, String workspace) async {
    await _dbHelper.updateMonthMetadata(monthTitle, workspace: workspace);
    await setWorkspace(workspace);
  }

  /// 7) USO FREQUENTE: retorna os produtos comprados com maior recorrência no histórico
  /// do usuário para adição em 1 toque (ordenados por frequência e última ocorrência).
  List<Map<String, dynamic>> getFrequentProducts({
    int limit = 10,
    bool excludeCurrentItems = true,
  }) {
    final currentNames = excludeCurrentItems
        ? _items.map((it) => Utils.normalize(it.name)).toSet()
        : <String>{};

    final Map<String, Map<String, dynamic>> aggregated = {};

    void registerEntry({
      required String name,
      required String category,
      double price = 0.0,
      String? barcode,
      String? supermarket,
      String month = '',
    }) {
      final trimmed = name.trim();
      if (trimmed.length < 2) return;
      final norm = Utils.normalize(trimmed);
      if (norm.isEmpty || currentNames.contains(norm)) return;

      final existing = aggregated[norm];
      if (existing == null) {
        aggregated[norm] = {
          'name': trimmed,
          'category': category.isNotEmpty ? category : suggestCategoryForName(trimmed),
          'lastPrice': price > 0 ? price : 0.0,
          'barcode': Item.parseBarcode(barcode),
          'supermarket': (supermarket != null && supermarket.trim().isNotEmpty) ? supermarket.trim() : null,
          'count': 1,
          'months': <String>{if (month.isNotEmpty) month},
        };
      } else {
        final monthsSet = existing['months'] as Set<String>;
        if (month.isEmpty || monthsSet.add(month)) {
          existing['count'] = (existing['count'] as int) + 1;
        }
        if (price > 0) {
          existing['lastPrice'] = price;
        }
        if (existing['barcode'] == null) {
          existing['barcode'] = Item.parseBarcode(barcode);
        }
        if (existing['supermarket'] == null && supermarket != null && supermarket.trim().isNotEmpty) {
          existing['supermarket'] = supermarket.trim();
        }
      }
    }

    for (final entries in _priceHistoryCache.values) {
      for (final entry in entries) {
        final name = (entry['name'] as String? ?? '').trim();
        if (name.isEmpty) continue;
        registerEntry(
          name: name,
          category: (entry['category'] as String?) ?? suggestCategoryForName(name),
          price: (entry['price'] as num?)?.toDouble() ?? 0.0,
          barcode: entry['barcode'] as String?,
          supermarket: entry['supermarket'] as String?,
          month: (entry['month'] as String?) ?? '',
        );
      }
    }

    for (final cacheEntry in _itemsCache.entries) {
      final month = cacheEntry.key;
      for (final it in cacheEntry.value) {
        registerEntry(
          name: it.name,
          category: it.category,
          price: it.unitPrice,
          barcode: it.barcode,
          supermarket: it.supermarket,
          month: month,
        );
      }
    }

    final ranked = aggregated.values.map((m) {
      return {
        'name': m['name'],
        'category': m['category'],
        'lastPrice': m['lastPrice'],
        'barcode': m['barcode'],
        'supermarket': m['supermarket'],
        'count': m['count'],
      };
    }).toList();

    ranked.sort((a, b) {
      final countCmp = (b['count'] as int).compareTo(a['count'] as int);
      if (countCmp != 0) return countCmp;
      return (a['name'] as String).toLowerCase().compareTo((b['name'] as String).toLowerCase());
    });

    if (ranked.length <= limit) return ranked;
    return ranked.sublist(0, limit);
  }

  @override
  void dispose() {
    _savePriceHistoryTimer?.cancel();
    _backupSnapshotTimer?.cancel();
    super.dispose();
  }
}
