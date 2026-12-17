import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:decimal/decimal.dart';
import 'package:provider/provider.dart';

import '../../../core/i18n/translator.dart';
import '../../../core/providers/theme_provider.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../core/database/database_manager.dart';
import '../../../core/models/account.dart';
import '../../../core/theme/peadra_colors.dart';
import '../../../core/services/currency_service.dart';
import '../../../core/services/stock_service.dart';
import '../../../core/responsive/responsive_layout.dart';
import '../../../shared/widgets/peadra_modal.dart';
import '../../../shared/widgets/tag_chip.dart';
import '../../../shared/widgets/comma_to_dot_formatter.dart';
import '../../../shared/widgets/appear_animation.dart';
import '../../dashboard/presentation/dashboard_shell.dart';

class AccountsView extends StatefulWidget {
  const AccountsView({super.key});

  @override
  State<AccountsView> createState() => _AccountsViewState();
}

class _AccountsViewState extends State<AccountsView> {
  final _db = DatabaseManager.instance;
  List<AccountWithBalance> _accounts = [];
  final Map<String, Decimal> _stockTotals = {};
  Decimal _checkingConverted = Decimal.zero;
  Decimal _savingsConverted = Decimal.zero;
  bool _loading = true;
  String _lastCurrency = '';
  StreamSubscription<void>? _remoteDataSub;
  // Bumped each time the view is re-entered after having been left; cards
  // entrance animations key on it to replay on refocus while the loaded
  // accounts stay in memory (see LazyKeepAliveStack).
  int _appearEpoch = 0;
  ValueNotifier<int>? _activationSignal;
  int? _lastReplayAt;

  @override
  void initState() {
    super.initState();
    _remoteDataSub = DatabaseManager.instance.onRemoteDataApplied.listen((_) {
      _loadAccounts();
    });
    // The shell re-shows this cached view instead of remounting it (keep-
    // alive stack); listen so cards replay their entrance on every refocus.
    // This view always sits at slot 3 of the shell's views list.
    final signal = LazyKeepAliveStack.activationSignals[3];
    _activationSignal = signal;
    signal.addListener(_onViewReactivated);
  }

  void _onViewReactivated() {
    // A replay starting within ~100 ms of the previous one is invisible
    // (it just restarts the same entrance); several activation triggers
    // can land across consecutive frames, so suppress instead of
    // coalescing per-frame.
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_lastReplayAt != null && now - _lastReplayAt! < 100) return;
    _lastReplayAt = now;
    // Balances may have changed while another view was shown.
    _loadAccounts();
    if (mounted) setState(() => _appearEpoch++);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final currency = context.watch<SettingsProvider>().currency;
    if (currency != _lastCurrency) {
      _lastCurrency = currency;
      _loadAccounts();
    }
  }

  @override
  void dispose() {
    _remoteDataSub?.cancel();
    _activationSignal?.removeListener(_onViewReactivated);
    super.dispose();
  }

  Future<void> _loadAccounts() async {
    final currency = _lastCurrency.isNotEmpty
        ? _lastCurrency
        : context.read<SettingsProvider>().currency;
    final accounts = await _db.getAccountsWithBalances();
    final stockTotals = <String, Decimal>{};
    for (final a in accounts.where((a) => a.isStock)) {
      final snapshot = await StockService.instance.buildSnapshot(
        account: a,
        targetCurrency: currency,
      );
      if (snapshot != null) stockTotals[a.id!] = snapshot.total;
    }
    // Balances are already valued in each account's currency; convert here
    // instead of running getBalance()/getSavingsTotal() over every
    // transaction again.
    var checking = Decimal.zero;
    var savings = Decimal.zero;
    for (final a in accounts) {
      final converted = a.currency == currency
          ? a.balance
          : a.balance *
                Decimal.parse(
                  ((await _db.getExchangeRate(a.currency, currency)) ?? 1.0)
                      .toString(),
                );
      if (a.isChecking) checking += converted;
      if (a.isSavings) savings += converted;
    }
    if (mounted) {
      setState(() {
        _accounts = accounts;
        _stockTotals
          ..clear()
          ..addAll(stockTotals);
        _checkingConverted = checking;
        _savingsConverted = savings;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeName = context.watch<ThemeProvider>().themeName;
    final colors = PeadraTheme.getColors(themeName);
    // Single subscription path for currency: didChangeDependencies (watch
    // above) reloads on change; read here avoids a second subscription.
    final currency = context.read<SettingsProvider>().currency;

    return Padding(
      padding: ResponsiveLayout.pagePaddingAll(context).copyWith(bottom: 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  Translator.t('acc_title'),
                  style: TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.bold,
                    color: colors.text,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (!_loading && _accounts.isNotEmpty)
            _buildConvertedTotals(colors, currency),
          Expanded(
            child: _loading
                ? Center(child: CircularProgressIndicator(color: colors.accent))
                : _accounts.isEmpty
                ? Center(
                    child: Text(
                      Translator.t('dash_no_assets'),
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 16,
                      ),
                    ),
                  )
                : GridView.builder(
                    padding: const EdgeInsets.only(bottom: 12),
                    gridDelegate: ResponsiveLayout.isPhone(context)
                        ? const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 1,
                            childAspectRatio: 2.4,
                            mainAxisSpacing: 12,
                            crossAxisSpacing: 12,
                          )
                        : const SliverGridDelegateWithMaxCrossAxisExtent(
                            maxCrossAxisExtent: 300,
                            childAspectRatio: 1.6,
                            mainAxisSpacing: 12,
                            crossAxisSpacing: 12,
                          ),
                    itemCount: _accounts.length + 1,
                    itemBuilder: (context, index) {
                      if (index < _accounts.length) {
                        final account = _accounts[index];
                        // Keyed by the appear epoch: bumping it (view
                        // re-entered) recreates the wrapper state so the
                        // staggered entrance replays, while plain refreshes
                        // — same epoch — keep the settled cards untouched.
                        return AppearAnimation(
                          key: ValueKey('appear:${account.id}:$_appearEpoch'),
                          index: index,
                          child: _buildAccountCard(account, colors, currency),
                        );
                      }
                      return _buildCreateAccountCard(colors);
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildAccountCard(
    AccountWithBalance acct,
    PeadraColors colors,
    String defaultCurrency,
  ) {
    final accountColor = PeadraTheme.hexToColor(acct.color);
    final displayCurrency = acct.currency.isNotEmpty
        ? acct.currency
        : defaultCurrency;
    final balance = acct.isStock
        ? (_stockTotals[acct.id] ?? acct.startingAmount)
        : acct.balance;
    final balanceCurrency =
        acct.isStock ? defaultCurrency : displayCurrency;

    return Card(
      color: colors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: accountColor,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    _accountTypeIcon(acct),
                    size: 18,
                    color: TagChip.readableTextColor(accountColor),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          acct.name,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: colors.text,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (acct.isDefault) ...[
                        const SizedBox(width: 4),
                        Icon(
                          Icons.star_rounded,
                          size: 16,
                          color: colors.accent,
                        ),
                      ],
                    ],
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: Translator.t('btn_menu'),
                  icon: Icon(
                    Icons.more_vert,
                    color: colors.placeholderColor,
                    size: 20,
                  ),
                  onSelected: (v) => _handleMenuAction(v, acct, colors),
                  itemBuilder: (_) => [
                    if (!acct.isStock)
                      PopupMenuItem(
                        value: 'default',
                        child: Row(
                          children: [
                            Icon(
                              acct.isDefault
                                  ? Icons.check_circle
                                  : Icons.radio_button_unchecked,
                              size: 18,
                              color: acct.isDefault
                                  ? colors.accent
                                  : colors.text,
                            ),
                            const SizedBox(width: 8),
                            Text(Translator.t('acc_default')),
                          ],
                        ),
                      ),
                    PopupMenuItem(
                      value: 'edit',
                      child: Row(
                        children: [
                          Icon(
                            Icons.edit_outlined,
                            size: 18,
                            color: colors.text,
                          ),
                          const SizedBox(width: 8),
                          Text(Translator.t('btn_edit')),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: 'delete',
                      child: Row(
                        children: [
                          Icon(
                            Icons.delete_outline,
                            size: 18,
                            color: colors.deleteColor,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            Translator.t('btn_delete'),
                            style: TextStyle(color: colors.deleteColor),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const Spacer(),
            Text(
              acct.isChecking
                  ? Translator.t('acc_checking')
                  : acct.isSavings
                      ? Translator.t('acc_savings')
                      : Translator.t('acc_stock'),
              style: TextStyle(fontSize: 12, color: colors.textSecondary),
            ),
            const SizedBox(height: 4),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: _RollingDigitsText(
                CurrencyService.formatAmount(balance, balanceCurrency),
                TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                  color: balance >= Decimal.zero
                      ? colors.success
                      : colors.error,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildConvertedTotals(PeadraColors colors, String targetCurrency) {
    // Single pass over accounts: collect checking/savings splits and their
    // currency sets together instead of where().toList()+map().toSet() twice.
    var hasChecking = false;
    var hasSavings = false;
    final checkingCurrencies = <String>{};
    final savingsCurrencies = <String>{};
    for (final a in _accounts) {
      if (a.isChecking) {
        hasChecking = true;
        checkingCurrencies.add(a.currency);
      }
      if (a.isSavings) {
        hasSavings = true;
        savingsCurrencies.add(a.currency);
      }
    }
    final showChecking = hasChecking && checkingCurrencies.length > 1;
    final showSavings = hasSavings && savingsCurrencies.length > 1;
    if (!showChecking && !showSavings) return const SizedBox.shrink();
    return Card(
      color: colors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Column(
          children: [
            if (showChecking)
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    Translator.t('acc_checking_total'),
                    style: TextStyle(fontSize: 12, color: colors.textSecondary),
                  ),
                  _RollingDigitsText(
                    CurrencyService.formatAmount(
                      _checkingConverted,
                      targetCurrency,
                    ),
                    TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: colors.text,
                    ),
                  ),
                ],
              ),
            if (showChecking && showSavings) const SizedBox(height: 8),
            if (showSavings)
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    Translator.t('acc_savings_total'),
                    style: TextStyle(fontSize: 12, color: colors.textSecondary),
                  ),
                  Text(
                    CurrencyService.formatAmount(
                      _savingsConverted,
                      targetCurrency,
                    ),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: colors.text,
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCreateAccountCard(PeadraColors colors) {
    return Card(
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: colors.placeholderColor.withValues(alpha: 0.4),
          width: 1.5,
          style: BorderStyle.solid,
        ),
      ),
      child: InkWell(
        onTap: () => _showAddAccountDialog(colors),
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.add, size: 32, color: colors.placeholderColor),
              const SizedBox(height: 8),
              Text(
                Translator.t('acc_create_account'),
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: colors.placeholderColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _handleMenuAction(
    String action,
    AccountWithBalance acct,
    PeadraColors colors,
  ) {
    if (action == 'edit') {
      _showEditAccountDialog(acct, colors);
    } else if (action == 'default') {
      // Radio semantics: the chosen account is the only default from now on.
      _db.setDefaultAccount(acct.id).then((_) {
        if (mounted) _loadAccounts();
      });
    } else if (action == 'delete') {
      _showDeleteConfirmation(acct, colors);
    }
  }

  void _showAddAccountDialog(PeadraColors colors) {
    final nameCtrl = TextEditingController();
    final startingAmountCtrl = TextEditingController(text: '0');
    String type = 'savings';
    String color = '#1976D2';
    String currency = context.read<SettingsProvider>().currency;

    showPeadraModal(
      context: context,
      builder: (ctx) => PeadraModal(
        title: Text(
          Translator.t('acc_add_account'),
          style: TextStyle(color: colors.text),
        ),
        content: StatefulBuilder(
          builder: (ctx, setDialogState) => SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  maxLength: 100,
                  decoration: InputDecoration(
                    labelText: Translator.t('acc_name'),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: type,
                  decoration: InputDecoration(
                    labelText: Translator.t('acc_type'),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  items: [
                    DropdownMenuItem(
                      value: 'checking',
                      child: Text(Translator.t('acc_checking')),
                    ),
                    DropdownMenuItem(
                      value: 'savings',
                      child: Text(Translator.t('acc_savings')),
                    ),
                    DropdownMenuItem(
                      value: 'stock',
                      child: Text(Translator.t('acc_stock')),
                    ),
                  ],
                  onChanged: (v) => setDialogState(() => type = v ?? 'savings'),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: currency,
                  decoration: InputDecoration(
                    labelText: Translator.t('acc_currency'),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  items: CurrencyService.allCodes
                      .map(
                        (c) => DropdownMenuItem(
                          value: c,
                          child: Text('$c ${CurrencyService.getSymbol(c)}'),
                        ),
                      )
                      .toList(),
                  onChanged: (v) => setDialogState(() => currency = v ?? 'EUR'),
                ),
                const SizedBox(height: 12),
                if (type != 'stock') ...[
                TextField(
                  controller: startingAmountCtrl,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                    signed: true,
                  ),
                  inputFormatters: const [CommaToDotFormatter()],
                  decoration: InputDecoration(
                    labelText: Translator.t(
                      type == 'stock'
                          ? 'acc_initial_cash'
                          : 'acc_starting_amount',
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                ],
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    Translator.t('acc_color'),
                    style: TextStyle(color: colors.text, fontSize: 12),
                  ),
                ),
                const SizedBox(height: 8),
                _buildColorPicker(
                  color,
                  (c) => setDialogState(() => color = c),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(Translator.t('btn_cancel')),
          ),
          ElevatedButton(
            onPressed: () async {
              if (nameCtrl.text.trim().isEmpty) return;
              final startingAmount =
                  Decimal.tryParse(startingAmountCtrl.text) ?? Decimal.zero;
              await _db.addAccount(
                nameCtrl.text.trim(),
                color,
                type,
                currency,
                startingAmount: startingAmount,
              );
              if (!ctx.mounted) return;
              Navigator.pop(ctx);
              _loadAccounts();
            },
            style: ElevatedButton.styleFrom(backgroundColor: colors.accent),
            child: Text(
              Translator.t('btn_save'),
              style: const TextStyle(color: Colors.white),
            ),
          ),
        ],
      ),
    );
  }

  void _showEditAccountDialog(AccountWithBalance acct, PeadraColors colors) {
    final nameCtrl = TextEditingController(text: acct.name);
    final startingAmountCtrl = TextEditingController(
      text: acct.startingAmount.toString(),
    );
    String type = acct.type;
    String color = acct.color;
    String currency = acct.currency.isNotEmpty
        ? acct.currency
        : context.read<SettingsProvider>().currency;

    showPeadraModal(
      context: context,
      builder: (ctx) => PeadraModal(
        title: Text(
          Translator.t('acc_edit_account'),
          style: TextStyle(color: colors.text),
        ),
        content: StatefulBuilder(
          builder: (ctx, setDialogState) => SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  maxLength: 100,
                  decoration: InputDecoration(
                    labelText: Translator.t('acc_name'),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: type,
                  decoration: InputDecoration(
                    labelText: Translator.t('acc_type'),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  items: [
                    DropdownMenuItem(
                      value: 'checking',
                      child: Text(Translator.t('acc_checking')),
                    ),
                    DropdownMenuItem(
                      value: 'savings',
                      child: Text(Translator.t('acc_savings')),
                    ),
                    DropdownMenuItem(
                      value: 'stock',
                      child: Text(Translator.t('acc_stock')),
                    ),
                  ],
                  onChanged: (v) => setDialogState(() => type = v ?? acct.type),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: currency,
                  decoration: InputDecoration(
                    labelText: Translator.t('acc_currency'),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  items: CurrencyService.allCodes
                      .map(
                        (c) => DropdownMenuItem(
                          value: c,
                          child: Text('$c ${CurrencyService.getSymbol(c)}'),
                        ),
                      )
                      .toList(),
                  onChanged: (v) => setDialogState(() => currency = v ?? 'EUR'),
                ),
                const SizedBox(height: 12),
                // A stock account carries its cash over, so the starting
                // amount is derived from it instead of being editable.
                if (type != 'stock' && !acct.isStock) ...[
                TextField(
                  controller: startingAmountCtrl,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                    signed: true,
                  ),
                  inputFormatters: const [CommaToDotFormatter()],
                  decoration: InputDecoration(
                    labelText: Translator.t(
                      type == 'stock'
                          ? 'acc_initial_cash'
                          : 'acc_starting_amount',
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                ],
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    Translator.t('acc_color'),
                    style: TextStyle(color: colors.text, fontSize: 12),
                  ),
                ),
                const SizedBox(height: 8),
                _buildColorPicker(
                  color,
                  (c) => setDialogState(() => color = c),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(Translator.t('btn_cancel')),
          ),
          ElevatedButton(
            onPressed: () async {
              if (nameCtrl.text.trim().isEmpty) return;
              if (acct.isStock && type != 'stock') {
                final openLines = await _db.getStockLines(acct.id!);
                if (openLines.isNotEmpty) {
                  if (ctx.mounted) _showSellStocksFirstDialog(colors);
                  return;
                }
              }
              final startingAmount =
                  Decimal.tryParse(startingAmountCtrl.text) ?? Decimal.zero;
              final saved = await _db.updateAccount(
                acct.id!,
                nameCtrl.text.trim(),
                color,
                type: type,
                currency: currency,
                startingAmount: startingAmount,
                updateNameInTransactions: true,
              );
              if (!ctx.mounted) return;
              if (!saved) {
                _showSellStocksFirstDialog(colors);
                return;
              }
              Navigator.pop(ctx);
              _loadAccounts();
            },
            style: ElevatedButton.styleFrom(backgroundColor: colors.accent),
            child: Text(
              Translator.t('btn_save'),
              style: const TextStyle(color: Colors.white),
            ),
          ),
        ],
      ),
    );
  }

  void _showSellStocksFirstDialog(PeadraColors colors) {
    showPeadraModal(
      context: context,
      builder: (ctx) => PeadraModal(
        title: Text(
          Translator.t('acc_change_type_blocked'),
          style: TextStyle(color: colors.text),
        ),
        content: Text(
          Translator.t('acc_sell_stocks_first'),
          style: TextStyle(color: colors.textSecondary),
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: colors.accent),
            onPressed: () => Navigator.pop(ctx),
            child: Text(
              Translator.t('btn_close'),
              style: const TextStyle(color: Colors.white),
            ),
          ),
        ],
      ),
    );
  }

  void _showDeleteConfirmation(AccountWithBalance acct, PeadraColors colors) {
    bool deleteTransactions = false;
    bool deleteStartingAmount = false;

    showPeadraModal(
      context: context,
      builder: (ctx) => PeadraModal(
        title: Text(
          Translator.t('acc_delete_account'),
          style: TextStyle(color: colors.text),
        ),
        content: StatefulBuilder(
          builder: (ctx, setDialogState) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                Translator.t('acc_delete_confirm'),
                style: TextStyle(color: colors.textSecondary),
              ),
              if (!acct.isStock) ...[
              const SizedBox(height: 16),
              Row(
                children: [
                  Checkbox(
                    value: deleteTransactions,
                    onChanged: (v) =>
                        setDialogState(() => deleteTransactions = v ?? false),
                    activeColor: colors.deleteColor,
                  ),
                  Expanded(
                    child: Text(
                      Translator.t('acc_delete_transactions'),
                      style: TextStyle(color: colors.text, fontSize: 13),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Checkbox(
                    value: deleteStartingAmount,
                    onChanged: (v) =>
                        setDialogState(() => deleteStartingAmount = v ?? false),
                    activeColor: colors.deleteColor,
                  ),
                  Expanded(
                    child: Text(
                      Translator.t('acc_delete_starting_amount'),
                      style: TextStyle(color: colors.text, fontSize: 13),
                    ),
                  ),
                ],
              ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(Translator.t('btn_cancel')),
          ),
          ElevatedButton(
            onPressed: () async {
              await _db.deleteAccount(
                acct.id!,
                deleteTransactions: deleteTransactions,
                deleteStartingAmount: deleteStartingAmount,
              );
              if (!ctx.mounted) return;
              Navigator.pop(ctx);
              _loadAccounts();
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: colors.deleteColor,
            ),
            child: Text(
              Translator.t('btn_delete'),
              style: const TextStyle(color: Colors.white),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildColorPicker(
    String currentColor,
    Function(String) onColorSelected,
  ) {
    final presetColors = PeadraTheme.presetColors;

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: presetColors.map((hex) {
        final isSelected = hex == currentColor;
        return GestureDetector(
          onTap: () => onColorSelected(hex),
          child: Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: PeadraTheme.hexToColor(hex),
              shape: BoxShape.circle,
              border: Border.all(
                color: isSelected ? Colors.white : Colors.transparent,
                width: 3,
              ),
              boxShadow: isSelected
                  ? [
                      BoxShadow(
                        color: PeadraTheme.hexToColor(
                          hex,
                        ).withValues(alpha: 0.6),
                        blurRadius: 8,
                        spreadRadius: 1,
                      ),
                    ]
                  : null,
            ),
            child: isSelected
                ? const Icon(Icons.check, color: Colors.white, size: 18)
                : null,
          ),
        );
      }).toList(),
    );
  }
}

/// Odometer-style reveal for the hero amount: every character starts
/// clipped below the line and rolls up to rest, each delayed by its index
/// so the digits arrive one after another, left to right. Plays once when
/// the widget first appears; later rebuilds keep the digits at rest.
class _RollingDigitsText extends StatelessWidget {
  const _RollingDigitsText(this.text, this.style);

  final String text;
  final TextStyle style;

  static const _duration = Duration(milliseconds: 600);

  @override
  Widget build(BuildContext context) {
    final line = (style.height ?? style.fontSize ?? 16.0) * 1.25;
    final charWidgets = <Widget>[];
    for (var i = 0; i < text.length; i++) {
      const maxStagger = 0.5; // last char starts at half the duration
      final start = text.length <= 1 ? 0.0 : (i / text.length) * maxStagger;
      charWidgets.add(
        ClipRect(
          child: TweenAnimationBuilder<double>(
            tween: Tween(begin: 1.0, end: 0.0),
            duration: _duration,
            curve: Interval(start, 1.0, curve: Curves.easeOutCubic),
            builder: (context, translateY, child) {
              return Transform.translate(
                offset: Offset(0, translateY * line),
                child: Text(text[i], style: style),
              );
            },
          ),
        ),
      );
    }
    // Per-character Text boxes skip kerning; for amounts the difference
    // is invisible.
    return Row(mainAxisSize: MainAxisSize.min, children: charWidgets);
  }
}

IconData _accountTypeIcon(Account acct) => acct.isChecking
    ? Icons.account_balance_wallet
    : acct.isSavings
        ? Icons.savings
        : Icons.show_chart;
