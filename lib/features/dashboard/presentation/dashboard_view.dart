import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:decimal/decimal.dart';
import 'package:provider/provider.dart';

import '../../../core/i18n/translator.dart';
import '../../../core/providers/theme_provider.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../core/providers/auth_provider.dart';
import '../../../core/database/database_manager.dart';
import '../../../core/theme/peadra_colors.dart';
import '../../../core/services/currency_service.dart';
import '../../../core/services/stock_service.dart';
import '../../../core/models/account.dart';
import 'charts/category_pie_chart.dart';
import 'dashboard_view_desktop.dart';
import 'dashboard_view_mobile.dart';
import 'widgets/custom_range_dialog.dart';
import 'widgets/stat_card_grid.dart';
import 'widgets/stat_comparison_modal.dart';
import '../../../shared/widgets/peadra_modal.dart';

class DashboardView extends StatefulWidget {
  final int refreshSignal;

  const DashboardView({super.key, this.refreshSignal = 0});

  @override
  State<DashboardView> createState() => _DashboardViewState();
}

class _DashboardViewState extends State<DashboardView> {
  final _db = DatabaseManager.instance;
  Decimal _balance = Decimal.zero;
  Decimal _savings = Decimal.zero;
  Decimal _totalAssets = Decimal.zero;
  Decimal _previousBalance = Decimal.zero;
  Decimal _previousIncome = Decimal.zero;
  Decimal _previousExpenses = Decimal.zero;
  Decimal _previousSavings = Decimal.zero;
  Decimal _previousTotalAssets = Decimal.zero;
  Decimal _previousTotalAssetsMonthAgo = Decimal.zero;
  Decimal _totalAssetsBeforeLastMonth = Decimal.zero;
  Decimal _totalAssetsAtLastMonthSameDay = Decimal.zero;
  Map<String, Decimal> _monthlySummary = {};
  List<Map<String, dynamic>> _accountsDistribution = [];
  List<Map<String, dynamic>> _cashFlowData = [];
  List<Map<String, dynamic>> _assetsHistory = [];
  Map<String, Decimal> _monthlyExpenses = {};
  Map<String, Decimal> _monthlyIncomes = {};
  Map<String, String> _tagColors = {};
  Map<String, dynamic> _lifetimeStats = {};
  String? _expenseDrillTag;
  String? _incomeDrillTag;
  bool _expenseShowAll = false;
  bool _incomeShowAll = false;
  String? _assetsDrillType;
  bool _assetsShowAll = false;
  Map<String, Decimal> _expenseDrillData = {};
  Map<String, Decimal> _incomeDrillData = {};
  bool _expenseDrillLoading = false;
  bool _incomeDrillLoading = false;
  bool _loading = true;
  int _selectedMonths = 6;
  String? _customStart;
  String? _customEnd;

  bool get _isCustomRange => _customStart != null && _customEnd != null;
  String _lastCurrency = '';
  String _lastMonthMode = '';
  String _lastDashboardPieView = '';
  String _lastAssetsGranularity = '';
  StockSnapshot? _stockSnapshot;
  List<Account> _stockAccounts = [];
  Map<String, StockSnapshot> _stockSnapshots = {};
  bool _stockRefreshRequested = false;

  @override
  void initState() {
    super.initState();
    StockService.instance.addListener(_onStockQuotesChanged);
  }

  @override
  void dispose() {
    StockService.instance.removeListener(_onStockQuotesChanged);
    super.dispose();
  }

  void _onStockQuotesChanged() {
    _loadData();
  }

  @override
  void didUpdateWidget(DashboardView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.refreshSignal != oldWidget.refreshSignal) {
      _loadData();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final currency =
        context.watch<SettingsProvider>().currency;
    final monthMode =
        context.watch<SettingsProvider>().monthMode;
    final categoriesView =
        context.watch<SettingsProvider>().dashboardPieView;
    final assetsGranularity =
        context.watch<SettingsProvider>().assetsGranularity;
    if (currency != _lastCurrency ||
        monthMode != _lastMonthMode ||
        categoriesView != _lastDashboardPieView ||
        assetsGranularity != _lastAssetsGranularity) {
      _lastCurrency = currency;
      _lastMonthMode = monthMode;
      _lastDashboardPieView = categoriesView;
      _lastAssetsGranularity = assetsGranularity;
      _loadData();
    }
  }

  Future<void> _loadData() async {
    try {
      final currency = context.read<SettingsProvider>().currency;
      final monthMode = context.read<SettingsProvider>().monthMode;
      final isRolling = monthMode == 'rolling';
      final isTagMode = context.read<SettingsProvider>().dashboardPieView == 'tags';
      final assetsGranularity = context.read<SettingsProvider>().assetsGranularity;

      final now = DateTime.now();
      final thisMonthStart = DateTime(now.year, now.month, 1).toIso8601String().substring(0, 10);
      // Calendar-month baselines for the growth evolution: patrimony at the
      // start of last month, and at the same day of last month (clamped to
      // the shorter month), so month-to-date growth is compared fairly.
      final lastMonthStart = DateTime(now.year, now.month - 1, 1)
          .toIso8601String()
          .substring(0, 10);
      final lastMonthLastDay = DateTime(now.year, now.month, 0).day;
      final lastMonthSameDayEnd = DateTime(now.year, now.month - 1,
              (now.day < lastMonthLastDay ? now.day : lastMonthLastDay) + 1)
          .toIso8601String()
          .substring(0, 10);
      // Balance/savings percentages use the same comparison as the flow
      // cards: the amount one month before (same day last month, or 30 days
      // back in rolling mode), instead of the start of this month.
      final balanceBaselineDate = isRolling
          ? now
              .subtract(const Duration(days: 30))
              .toIso8601String()
              .substring(0, 10)
          : lastMonthSameDayEnd;
      final isCustom = _isCustomRange;
      final customStart = _customStart;
      final customEnd = _customEnd;
      final results = await Future.wait([
        _safeQuery(() => _db.getBalance(targetCurrency: currency)),
        _safeQuery(() => _db.getSavingsTotal(targetCurrency: currency)),
        _safeQuery(() => _db.getTotalPatrimony(targetCurrency: currency)),
        _safeQuery(() => isRolling
            ? _db.getRollingSummary()
            : _db.getMonthlySummary(targetCurrency: currency)),
        _safeQuery(() => _db.getAccountsDistribution(
            targetCurrency: currency,
            endDate: isCustom ? customEnd : null)),
        _safeQuery(() => isCustom
            ? _db.getCashFlowDataForRange(
                startDate: customStart!,
                endDate: customEnd!,
                targetCurrency: currency)
            : _db.getCashFlowData(months: _selectedMonths, targetCurrency: currency)),
        _safeQuery(() => isCustom
            ? _db.getAssetsHistoryForRange(
                startDate: customStart!,
                endDate: customEnd!,
                targetCurrency: currency,
                granularity: assetsGranularity)
            : _db.getAssetsHistory(months: _selectedMonths, targetCurrency: currency, granularity: assetsGranularity)),
        _safeQuery(() => isCustom
            ? (isTagMode
                ? _db.getTagDistributionForRange(
                    transactionType: 'expense',
                    startDate: customStart!,
                    endDate: customEnd!,
                    targetCurrency: currency)
                : _db.getDistributionForRange(
                    transactionType: 'expense',
                    startDate: customStart!,
                    endDate: customEnd!,
                    targetCurrency: currency))
            : isRolling
                ? (isTagMode
                    ? _db.getRollingMonthTagDistribution(
                        transactionType: 'expense', targetCurrency: currency)
                    : _db.getRollingMonthDistribution(
                        transactionType: 'expense', targetCurrency: currency))
                : (isTagMode
                    ? _db.getCurrentMonthTagDistribution(
                        transactionType: 'expense', targetCurrency: currency)
                    : _db.getCurrentMonthDistribution(
                        transactionType: 'expense', targetCurrency: currency))),
        _safeQuery(() => isCustom
            ? (isTagMode
                ? _db.getTagDistributionForRange(
                    transactionType: 'income',
                    startDate: customStart!,
                    endDate: customEnd!,
                    targetCurrency: currency)
                : _db.getDistributionForRange(
                    transactionType: 'income',
                    startDate: customStart!,
                    endDate: customEnd!,
                    targetCurrency: currency))
            : isRolling
                ? (isTagMode
                    ? _db.getRollingMonthTagDistribution(
                        transactionType: 'income', targetCurrency: currency)
                    : _db.getRollingMonthDistribution(
                        transactionType: 'income', targetCurrency: currency))
                : (isTagMode
                    ? _db.getCurrentMonthTagDistribution(
                        transactionType: 'income', targetCurrency: currency)
                    : _db.getCurrentMonthDistribution(
                        transactionType: 'income', targetCurrency: currency))),
        _safeQuery(() {
          // Compare like with like: the current figure is month-to-date (or
          // the last 30 days in rolling mode), so the baseline uses the same
          // window instead of a full previous month.
          if (isRolling) {
            final previousEnd = now
                .subtract(const Duration(days: 31))
                .toIso8601String()
                .substring(0, 10);
            return _db.getRollingSummary(endDate: previousEnd);
          }
          final prevMonth = now.month == 1 ? 12 : now.month - 1;
          final prevYear = now.month == 1 ? now.year - 1 : now.year;
          return _db.getMonthlySummary(
              year: prevYear,
              month: prevMonth,
              targetCurrency: currency,
              untilDay: now.day);
        }),
        _safeQuery(() => _db.getSavingsTotal(
            targetCurrency: currency, before: balanceBaselineDate)),
        _safeQuery(() => isTagMode
            ? _db.getTagColors()
            : Future.value(<String, String>{})),
        _safeQuery(() =>
            _db.getBalance(targetCurrency: currency, before: balanceBaselineDate)),
        _safeQuery(() => _db.getLifetimeStats(targetCurrency: currency)),
        _safeQuery(() => _db.getTotalPatrimony(
            targetCurrency: currency, before: thisMonthStart)),
        _safeQuery(() => _db.getTotalPatrimony(
            targetCurrency: currency, before: lastMonthStart)),
        _safeQuery(() => _db.getTotalPatrimony(
            targetCurrency: currency, before: lastMonthSameDayEnd)),
        _safeQuery(() => isRolling
            ? _db.getTotalPatrimony(
                targetCurrency: currency, before: balanceBaselineDate)
            : Future<Decimal?>.value(null)),
      ]);

      final stockAccounts = await _db.getStockAccounts();
      final stockSnapshots = <String, StockSnapshot>{};
      for (final stockAccount in stockAccounts) {
        if (stockAccount.id == null) continue;
        final snapshot = await StockService.instance.buildSnapshot(
          account: stockAccount,
          targetCurrency: currency,
        );
        if (snapshot != null) stockSnapshots[stockAccount.id!] = snapshot;
      }
      final stockSnapshot = StockService.instance.aggregateSnapshots(
        stockSnapshots.values.toList(),
        targetCurrency: currency,
      );

      var totalAssets = (results[2] as Decimal?) ?? Decimal.zero;
      var previousTotalAssets = (results[14] as Decimal?) ?? Decimal.zero;
      var previousTotalAssetsMonthAgo = (results[17] as Decimal?) ??
          (results[16] as Decimal?) ??
          Decimal.zero;
      var totalAssetsBeforeLastMonth =
          (results[15] as Decimal?) ?? Decimal.zero;
      var totalAssetsAtLastMonthSameDay =
          (results[16] as Decimal?) ?? Decimal.zero;
      var accountsDistribution =
          (results[4] as List<Map<String, dynamic>>?) ?? [];
      var assetsHistory = (results[6] as List<Map<String, dynamic>>?) ?? [];

      if (stockSnapshot != null && stockAccounts.isNotEmpty) {
        totalAssets += stockSnapshot.total;
        previousTotalAssets += stockSnapshot.valueAt(thisMonthStart);
        previousTotalAssetsMonthAgo += stockSnapshot.valueAt(
          isRolling ? balanceBaselineDate : lastMonthSameDayEnd,
        );
        totalAssetsBeforeLastMonth +=
            stockSnapshot.valueAt(lastMonthStart);
        totalAssetsAtLastMonthSameDay +=
            stockSnapshot.valueAt(lastMonthSameDayEnd);
        accountsDistribution = [
          ...accountsDistribution,
          {
            'name': Translator.t('acc_stock'),
            'color': stockAccounts.first.color,
            'type': 'stock',
            'value': stockSnapshot.total.toDouble(),
            'nativeValue': stockSnapshot.total.toDouble(),
            'currency': currency,
          },
        ];
        assetsHistory = _addStockToHistory(assetsHistory, stockSnapshot);
      }

      if (mounted) {
        setState(() {
          _balance = (results[0] as Decimal?) ?? Decimal.zero;
          _savings = (results[1] as Decimal?) ?? Decimal.zero;
          _totalAssets = totalAssets;
          _monthlySummary = (results[3] as Map<String, Decimal>?) ?? {};
          _accountsDistribution = accountsDistribution;
          _cashFlowData = (results[5] as List<Map<String, dynamic>>?) ?? [];
          _assetsHistory = assetsHistory;
          _monthlyExpenses = (results[7] as Map<String, Decimal>?) ?? {};
          _monthlyIncomes = (results[8] as Map<String, Decimal>?) ?? {};
          final prevSummary = (results[9] as Map<String, Decimal>?) ?? {};
          _previousIncome = prevSummary['income'] ?? Decimal.zero;
          _previousExpenses = prevSummary['expenses'] ?? Decimal.zero;
          _previousBalance = (results[12] as Decimal?) ?? Decimal.zero;
          _previousSavings = (results[10] as Decimal?) ?? Decimal.zero;
          _tagColors = (results[11] as Map<String, String>?) ?? {};
          _lifetimeStats = (results[13] as Map<String, dynamic>?) ?? {};
          _previousTotalAssets = previousTotalAssets;
          _previousTotalAssetsMonthAgo = previousTotalAssetsMonthAgo;
          _totalAssetsBeforeLastMonth = totalAssetsBeforeLastMonth;
          _totalAssetsAtLastMonthSameDay = totalAssetsAtLastMonthSameDay;
          _stockSnapshot = stockSnapshot;
          _stockAccounts = stockAccounts;
          _stockSnapshots = stockSnapshots;
          _expenseDrillTag = null;
          _incomeDrillTag = null;
          _expenseShowAll = false;
          _incomeShowAll = false;
          _assetsDrillType = null;
          _assetsShowAll = false;
          _expenseDrillData = {};
          _incomeDrillData = {};
          _expenseDrillLoading = false;
          _incomeDrillLoading = false;
          _loading = false;
        });
        if (stockAccounts.isNotEmpty &&
            stockSnapshot != null &&
            !_stockRefreshRequested) {
          _stockRefreshRequested = true;
          unawaited(_refreshStockQuotes(stockAccounts));
        }
      }
    } catch (e, stack) {
      debugPrint('[DashboardView] _loadData error: $e\n$stack');
      if (mounted) {
        setState(() {
          _loading = false;
        });
      }
    }
  }

  Future<dynamic> _safeQuery<T>(Future<T> Function() query) async {
    try {
      return await query();
    } catch (e, stack) {
      debugPrint('[DashboardView] query failed: $e\n$stack');
      return null;
    }
  }

  Future<void> _refreshStockQuotes(List<Account> accounts) async {
    final tickers = <String>[];
    for (final account in accounts) {
      if (account.id == null) continue;
      final lines = await _db.getStockLines(account.id!);
      tickers.addAll(lines.map((l) => l.ticker));
    }
    if (tickers.isEmpty) return;
    await StockService.instance.refreshAll(tickers);
  }

  List<Map<String, dynamic>> _addStockToHistory(
    List<Map<String, dynamic>> history,
    StockSnapshot snapshot,
  ) {
    return history.map((point) {
      final month = point['month'];
      final stock = month is DateTime
          ? (snapshot.valueByMonth[
                  month.toIso8601String().substring(0, 7)] ??
              Decimal.zero)
          : snapshot.valueAt((point['date'] as String?) ?? '');
      return {
        ...point,
        'value': ((point['value'] as num?)?.toDouble() ?? 0.0) +
            stock.toDouble(),
      };
    }).toList();
  }

  Future<void> _loadChartData() async {
    try {
      final currency = context.read<SettingsProvider>().currency;
      final assetsGranularity = context.read<SettingsProvider>().assetsGranularity;
      final isCustom = _isCustomRange;

      final results = await Future.wait([
        isCustom
            ? _db.getCashFlowDataForRange(
                startDate: _customStart!,
                endDate: _customEnd!,
                targetCurrency: currency)
            : _db.getCashFlowData(months: _selectedMonths, targetCurrency: currency),
        isCustom
            ? _db.getAssetsHistoryForRange(
                startDate: _customStart!,
                endDate: _customEnd!,
                targetCurrency: currency,
                granularity: assetsGranularity)
            : _db.getAssetsHistory(months: _selectedMonths, targetCurrency: currency, granularity: assetsGranularity),
      ]);

      if (mounted) {
        setState(() {
          _cashFlowData = results[0];
          final history = results[1];
          _assetsHistory = _stockSnapshot == null
              ? history
              : _addStockToHistory(history, _stockSnapshot!);
        });
      }
    } catch (_) {}
  }

  Future<void> _drillIntoPie({required bool isExpense, required String tag}) async {
    if (isExpense) {
      if (_expenseDrillTag == tag) return;
      setState(() {
        _expenseDrillTag = tag;
        _expenseDrillData = {};
        _expenseDrillLoading = true;
      });
    } else {
      if (_incomeDrillTag == tag) return;
      setState(() {
        _incomeDrillTag = tag;
        _incomeDrillData = {};
        _incomeDrillLoading = true;
      });
    }
    try {
      final currency = context.read<SettingsProvider>().currency;
      final isRolling = context.read<SettingsProvider>().monthMode == 'rolling';
      final transactionType = isExpense ? 'expense' : 'income';
      final customStart = _customStart;
      final customEnd = _customEnd;
      final Map<String, Decimal> data = (customStart != null && customEnd != null)
          ? await _db.getTagDescriptionBreakdown(
              transactionType: transactionType,
              tag: tag,
              startDate: customStart,
              endDate: customEnd,
              targetCurrency: currency)
          : isRolling
              ? await _db.getRollingMonthTagDescriptionBreakdown(
                  transactionType: transactionType, tag: tag, targetCurrency: currency)
              : await _db.getCurrentMonthTagDescriptionBreakdown(
                  transactionType: transactionType, tag: tag, targetCurrency: currency);
      if (!mounted) return;
      setState(() {
        if (isExpense) {
          if (_expenseDrillTag != tag) return;
          _expenseDrillData = data;
          _expenseDrillLoading = false;
        } else {
          if (_incomeDrillTag != tag) return;
          _incomeDrillData = data;
          _incomeDrillLoading = false;
        }
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        if (isExpense) {
          _expenseDrillLoading = false;
        } else {
          _incomeDrillLoading = false;
        }
      });
    }
  }

  void _onPieSectionTap({required bool isExpense, required String tag}) {
    if (tag == Translator.t('dash_other')) {
      setState(() {
        if (isExpense) {
          _expenseShowAll = true;
        } else {
          _incomeShowAll = true;
        }
      });
      return;
    }
    _drillIntoPie(isExpense: isExpense, tag: tag);
  }

  void _onPieBack({required bool isExpense}) {
    final drilled = isExpense ? _expenseDrillTag != null : _incomeDrillTag != null;
    if (drilled) {
      _exitPieDrill(isExpense: isExpense);
      return;
    }
    setState(() {
      if (isExpense) {
        _expenseShowAll = false;
      } else {
        _incomeShowAll = false;
      }
    });
  }

  void _exitPieDrill({required bool isExpense}) {
    setState(() {
      if (isExpense) {
        _expenseDrillTag = null;
        _expenseDrillData = {};
        _expenseDrillLoading = false;
      } else {
        _incomeDrillTag = null;
        _incomeDrillData = {};
        _incomeDrillLoading = false;
      }
    });
  }

  Widget _buildStatCards(PeadraColors colors, String currency) {
    final currentIncome = _monthlySummary['income'] ?? Decimal.zero;
    final currentExpenses = _monthlySummary['expenses'] ?? Decimal.zero;
    final showSubtitles = context.read<SettingsProvider>().showStatSubtitles;

    final balanceChange = _changePct(_balance, _previousBalance);
    final incomeChange = _changePct(currentIncome, _previousIncome);
    final expensesChange = _changePct(currentExpenses, _previousExpenses);
    final savingsChange = _changePct(_savings, _previousSavings);

    final balanceText = CurrencyService.formatAmount(_balance, currency);
    final incomeText = CurrencyService.formatAmount(currentIncome, currency);
    final expensesText = CurrencyService.formatAmount(currentExpenses, currency);
    final savingsText = CurrencyService.formatAmount(_savings, currency);

    final cards = [
      _buildStatCard(
        title: Translator.t('dash_current_balance'),
        value: balanceText,
        change: balanceChange,
        icon: Icons.account_balance_wallet,
        iconColor: colors.info,
        bgColor: colors.info.withValues(alpha: 0.15),
        colors: colors,
        showSubtitle: showSubtitles,
        subtitle: Translator.t('dash_as_of_today'),
        onTap: () => _showStatDetail(
          colors: colors,
          currency: currency,
          kind: 'checking',
          title: Translator.t('dash_current_balance'),
          amountText: balanceText,
          change: balanceChange,
        ),
      ),
      _buildStatCard(
        title: Translator.t('dash_income'),
        value: incomeText,
        change: incomeChange,
        icon: Icons.trending_up,
        iconColor: colors.success,
        bgColor: colors.incomeBg,
        colors: colors,
        showSubtitle: showSubtitles,
        subtitle: Translator.t('dash_this_month'),
        onTap: () => _showStatDetail(
          colors: colors,
          currency: currency,
          kind: 'income',
          title: Translator.t('dash_income'),
          amountText: incomeText,
          change: incomeChange,
        ),
      ),
      _buildStatCard(
        title: Translator.t('dash_expenses'),
        value: expensesText,
        change: expensesChange,
        icon: Icons.trending_down,
        iconColor: colors.error,
        bgColor: colors.expenseBg,
        colors: colors,
        invertChange: true,
        showSubtitle: showSubtitles,
        subtitle: Translator.t('dash_this_month'),
        onTap: () => _showStatDetail(
          colors: colors,
          currency: currency,
          kind: 'expense',
          title: Translator.t('dash_expenses'),
          amountText: expensesText,
          change: expensesChange,
        ),
      ),
      _buildStatCard(
        title: Translator.t('dash_savings_outside'),
        value: savingsText,
        change: savingsChange,
        icon: Icons.savings,
        iconColor: colors.savingsIcon,
        bgColor: colors.savingsBg,
        colors: colors,
        showSubtitle: showSubtitles,
        subtitle: Translator.t('dash_as_of_today'),
        onTap: () => _showStatDetail(
          colors: colors,
          currency: currency,
          kind: 'savings',
          title: Translator.t('dash_savings_outside'),
          amountText: savingsText,
          change: savingsChange,
        ),
      ),
    ];

    return _buildResponsiveCards(cards);
  }

  /// Opens the comparison modal for one of the top stat cards, with a
  /// sentence that explains the percentage currently shown on the card.
  void _showStatDetail({
    required PeadraColors colors,
    required String currency,
    required String kind,
    required String title,
    required String amountText,
    required double? change,
  }) {
    final sentence = _statComparisonSentence(kind, amountText, change);
    showPeadraModal(
      context: context,
      builder: (ctx) => PeadraModal(
        title: Text(
          title,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w600,
            color: colors.text,
          ),
        ),
        content: StatComparisonContent(
          kind: kind,
          sentence: sentence,
          currency: currency,
          colors: colors,
        ),
      ),
    );
  }

  String _statComparisonSentence(
      String kind, String amountText, double? change) {
    final kindKey = switch (kind) {
      'income' => 'stat_cmp_earned',
      'expense' => 'stat_cmp_spent',
      'savings' => 'stat_cmp_saved',
      _ => 'stat_cmp_balance',
    };
    final base = Translator.t(kindKey, params: {'amount': amountText});
    if (change == null) return '$base.';
    final percentage = '${change.abs().toStringAsFixed(1)}%';
    final comparison = Translator.t(
        change >= 0 ? 'stat_cmp_more' : 'stat_cmp_less',
        params: {'percentage': percentage});
    return '$base, $comparison.';
  }

  Decimal _avgPerMonth(Decimal total, int months) {
    if (months <= 0) return Decimal.zero;
    return Decimal.parse((total.toDouble() / months).toStringAsFixed(2));
  }

  /// Percentage change from [previous] to [current]; null when there is no
  /// positive baseline to compare against (new account, empty savings...),
  /// in which case the card hides its indicator instead of faking +0.0%.
  double? _changePct(Decimal current, Decimal previous) =>
      previous > Decimal.zero
          ? (((current - previous) * Decimal.fromInt(100)) / previous)
              .toDouble()
          : null;

  /// Evolution (%) of a per-month mean: the mean including the current month
  /// compared with the mean of the months before it. This moves when the
  /// latest month differs from the historical average, unlike a raw
  /// month-over-month change. Null when there is no earlier month or no
  /// usable baseline.
  double? _meanChangePct(
      Decimal lifetimeTotal, Decimal currentMonth, int months) {
    if (months <= 1) return null;
    final previousTotal = lifetimeTotal - currentMonth;
    if (previousTotal <= Decimal.zero) return null;
    final currentMean = lifetimeTotal.toDouble() / months;
    final previousMean = previousTotal.toDouble() / (months - 1);
    return (currentMean - previousMean) * 100 / previousMean;
  }

  /// Evolution (%) of monthly patrimony growth: [current] growth against
  /// [previous] growth. Uses the absolute previous value so an improvement
  /// from a negative growth still reads positive. Null when last month had
  /// no growth to compare with.
  double? _growthChangePct(Decimal current, Decimal previous) {
    final previousValue = previous.toDouble();
    if (previousValue == 0) return null;
    return (current.toDouble() - previousValue) * 100 / previousValue.abs();
  }

  Widget _buildAverageSection(PeadraColors colors, String currency) {
    final income = _lifetimeStats['income'] as Decimal? ?? Decimal.zero;
    final expenses = _lifetimeStats['expenses'] as Decimal? ?? Decimal.zero;
    final startingTotal =
        _lifetimeStats['startingTotal'] as Decimal? ?? Decimal.zero;
    final months = _lifetimeStats['months'] as int? ?? 1;
    final showSubtitles = context.read<SettingsProvider>().showStatSubtitles;

    final totalGrowth = _totalAssets - startingTotal;
    final currentIncome =
        _lifetimeStats['monthIncome'] as Decimal? ?? Decimal.zero;
    final currentExpenses =
        _lifetimeStats['monthExpenses'] as Decimal? ?? Decimal.zero;
    final incomeChange = _meanChangePct(income, currentIncome, months);
    final expensesChange = _meanChangePct(expenses, currentExpenses, months);
    // Growth evolution: this month's patrimony growth (month-to-date) against
    // last month's growth over the same days, calendar months only.
    final thisMonthGrowth = _totalAssets - _previousTotalAssets;
    final lastMonthGrowth =
        _totalAssetsAtLastMonthSameDay - _totalAssetsBeforeLastMonth;
    final growthChange = _growthChangePct(thisMonthGrowth, lastMonthGrowth);
    final cards = [
      _buildStatCard(
        title: Translator.t('dash_avg_cost'),
        value: CurrencyService.formatAmount(
            _avgPerMonth(expenses, months), currency),
        change: expensesChange,
        icon: Icons.receipt_long,
        iconColor: colors.error,
        bgColor: colors.expenseBg,
        colors: colors,
        invertChange: true,
        showSubtitle: showSubtitles,
        subtitle: Translator.t('dash_per_month'),
      ),
      _buildStatCard(
        title: Translator.t('dash_avg_income'),
        value: CurrencyService.formatAmount(
            _avgPerMonth(income, months), currency),
        change: incomeChange,
        icon: Icons.trending_up,
        iconColor: colors.success,
        bgColor: colors.incomeBg,
        colors: colors,
        showSubtitle: showSubtitles,
        subtitle: Translator.t('dash_per_month'),
      ),
      _buildStatCard(
        title: Translator.t('dash_avg_growth'),
        value: CurrencyService.formatAmount(
            _avgPerMonth(totalGrowth, months), currency),
        change: growthChange,
        icon: Icons.show_chart,
        iconColor: colors.chartAsset,
        bgColor: colors.chartAsset.withValues(alpha: 0.12),
        colors: colors,
        showSubtitle: showSubtitles,
        subtitle: Translator.t('dash_per_month'),
      ),
      _buildStatCard(
        title: Translator.t('dash_total_growth'),
        value: CurrencyService.formatAmount(totalGrowth, currency),
        change: null,
        icon: Icons.account_balance,
        iconColor: colors.info,
        bgColor: colors.info.withValues(alpha: 0.15),
        colors: colors,
        showSubtitle: showSubtitles,
        subtitle: Translator.t('dash_since_start'),
      ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          Translator.t('dash_avg_section'),
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.bold,
            color: colors.text,
          ),
        ),
        const SizedBox(height: 12),
        _buildResponsiveCards(cards),
      ],
    );
  }

  Widget _buildResponsiveCards(List<Widget> cards) {
    return StatCardGrid(cards: cards);
  }

  Widget _buildStatCard({
    required String title,
    required String value,
    required double? change,
    required IconData icon,
    required Color iconColor,
    required Color bgColor,
    required PeadraColors colors,
    bool invertChange = false,
    String? subtitle,
    bool showSubtitle = true,
    VoidCallback? onTap,
  }) {
    return Card(
      color: colors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: bgColor,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(icon, color: iconColor, size: 20),
                  ),
                  if (change != null)
                    _buildChangeIndicator(change, colors, invert: invertChange),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: colors.textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 4),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: _RollingDigitsText(
                  value,
                  TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: colors.text,
                  ),
                ),
              ),
              if (showSubtitle) ...[
                const SizedBox(height: 2),
                Text(
                  // Always reserve the subtitle line (non-breaking space when
                  // empty) so every card keeps the same height.
                  subtitle ?? '\u00A0',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: colors.textSecondary,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildChangeIndicator(double change, PeadraColors colors,
      {bool invert = false, Color? color}) {
    final isPositive = change >= 0;
    final isGood = invert ? change <= 0 : change >= 0;
    final effectiveColor = color ?? (isGood ? colors.success : colors.error);
    final icon = isPositive ? Icons.arrow_upward : Icons.arrow_downward;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: effectiveColor, size: 14),
        Text(
          '${change >= 0 ? '+' : ''}${change.toStringAsFixed(1)}%',
          style: TextStyle(
            fontSize: 12,
            color: effectiveColor,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }

  Widget _buildCashFlowSection(PeadraColors colors) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          Translator.t('dash_cash_flow'),
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.bold,
            color: colors.text,
          ),
        ),
        const SizedBox(height: 12),
        _buildTimeFilterButtons(colors),
      ],
    );
  }

  Future<void> _pickCustomRange() async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    DateTime initialStart = today.subtract(const Duration(days: 30));
    DateTime initialEnd = today;
    if (_customStart != null) {
      final parsed = DateTime.tryParse(_customStart!);
      if (parsed != null && !parsed.isAfter(today)) initialStart = parsed;
    }
    if (_customEnd != null) {
      final parsed = DateTime.tryParse(_customEnd!);
      if (parsed != null && !parsed.isAfter(today)) initialEnd = parsed;
    }
    if (initialStart.isAfter(initialEnd)) initialStart = initialEnd;
    final themeName = context.read<ThemeProvider>().themeName;
    final colors = PeadraTheme.getColors(themeName);
    final firstTransaction = await _db.getFirstTransactionDate();
    if (!mounted) return;
    final picked = await showPeadraModal<DateTimeRange>(
      context: context,
      builder: (_) => CustomRangeDialog(
        initialStart: initialStart,
        initialEnd: initialEnd,
        lastDate: today,
        firstTransactionDate: firstTransaction,
        colors: colors,
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _customStart = picked.start.toIso8601String().substring(0, 10);
      _customEnd = picked.end.toIso8601String().substring(0, 10);
    });
    // Reload everything: the pie distributions also depend on the range,
    // not just the cash-flow/assets charts.
    _loadData();
  }

  void _clearCustomRange() {
    setState(() {
      _selectedMonths = 6;
      _customStart = null;
      _customEnd = null;
    });
    _loadData();
  }

  Widget _buildTimeFilterButtons(PeadraColors colors) {
    final options = [
      {'label': Translator.t('period_3m'), 'value': 3},
      {'label': Translator.t('period_6m'), 'value': 6},
      {'label': Translator.t('period_1y'), 'value': 12},
      {'label': Translator.t('segment_all'), 'value': 24},
      {'label': Translator.t('period_custom'), 'value': -1},
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Container(
            decoration: BoxDecoration(
              color: colors.surface,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: options.map((option) {
              final value = option['value'] as int;
              final isCustomOption = value == -1;
              final isSelected = isCustomOption
                  ? _isCustomRange
                  : !_isCustomRange && _selectedMonths == value;
              return GestureDetector(
                onTap: () {
                  if (isCustomOption) {
                    _pickCustomRange();
                    return;
                  }
                  setState(() {
                    _selectedMonths = value;
                    _customStart = null;
                    _customEnd = null;
                  });
                  // Preset and custom-range switches only affect the
                  // cash-flow / assets-history charts, so reuse the light
                  // 2-query chart loader instead of the full _loadData.
                  _loadChartData();
                },
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  decoration: BoxDecoration(
                    color: isSelected ? colors.accent : Colors.transparent,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    option['label'] as String,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight:
                          isSelected ? FontWeight.w600 : FontWeight.w500,
                      color:
                          isSelected ? Colors.white : colors.textSecondary,
                    ),
                  ),
                ),
              );
            }).toList(),
            ),
          ),
        ),
        if (_isCustomRange)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.date_range,
                    size: 14, color: colors.textSecondary),
                const SizedBox(width: 6),
                GestureDetector(
                  onTap: _pickCustomRange,
                  child: Text(
                    '$_customStart → $_customEnd',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: colors.text,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: _clearCustomRange,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(Icons.close,
                        size: 14, color: colors.textSecondary),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildPieChartCard(PeadraColors colors, String title,
      Map<String, Decimal> data, String currency, int maxCategories,
      {Map<String, String> itemColors = const {},
      String? drillTag,
      Map<String, Decimal>? drillData,
      bool drillLoading = false,
      bool showAll = false,
      ValueChanged<String>? onSectionTap,
      VoidCallback? onBack}) {
    final drilled = drillTag != null;
    final expanded = drilled || showAll;
    final effectiveData = drilled ? (drillData ?? <String, Decimal>{}) : data;
    final effectiveMax = showAll && !drilled ? effectiveData.length : maxCategories;
    final pieData = effectiveData.entries.map((e) {
      final entryColor = itemColors[e.key];
      return {
        'label': e.key,
        'amount': e.value,
        'color': ?entryColor,
      };
    }).toList();

    return Card(
      color: colors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: SizedBox(
          height: 220,
          child: drillLoading
              ? Center(
                  child: CircularProgressIndicator(color: colors.accent),
                )
              : AnimatedSwitcher(
                  duration: const Duration(milliseconds: 350),
                  switchInCurve: Curves.easeOut,
                  switchOutCurve: Curves.easeIn,
                  transitionBuilder: (child, animation) {
                    return FadeTransition(
                      opacity: animation,
                      child: ScaleTransition(
                        scale: Tween<double>(begin: 0.96, end: 1.0)
                            .animate(animation),
                        child: child,
                      ),
                    );
                  },
                    child: CategoryPieChart(
                      key: ValueKey<String>(drilled
                          ? 'drill:$drillTag'
                          : (showAll ? 'all' : 'tags')),
                      data: pieData,
                      colors: colors,
                      title: drilled ? drillTag : title,
                      onTitleBack: expanded ? onBack : null,
                      currency: currency,
                      maxCategories: effectiveMax,
                      onSectionTap: drilled ? null : onSectionTap,
                    ),
                ),
        ),
      ),
    );
  }

  void _onAssetsSectionTap({required String label}) {
    if (label == Translator.t('dash_other')) {
      setState(() => _assetsShowAll = true);
      return;
    }
    if (label == Translator.t('acc_type_checking') ||
        label == Translator.t('acc_type_savings') ||
        label == Translator.t('acc_stock')) {
      final type = label == Translator.t('acc_type_checking')
          ? 'checking'
          : label == Translator.t('acc_type_savings')
              ? 'savings'
              : 'stock';
      if (_assetsDrillType == type) return;
      setState(() {
        _assetsDrillType = type;
        _assetsShowAll = false;
      });
    }
  }

  void _onAssetsBack() {
    setState(() {
      if (_assetsDrillType != null) {
        _assetsDrillType = null;
        _assetsShowAll = false;
      } else {
        _assetsShowAll = false;
      }
    });
  }

  Widget _buildAssetsDistributionPieChart(
      PeadraColors colors, String currency, int maxCategories) {
    final checkingLabel = Translator.t('acc_type_checking');
    final savingsLabel = Translator.t('acc_type_savings');
    final stockLabel = Translator.t('acc_stock');

    Decimal clampPositive(num v) =>
        Decimal.parse(v.clamp(0.0, double.infinity).toString());

    final Map<String, Decimal> typeData = {
      checkingLabel: Decimal.zero,
      savingsLabel: Decimal.zero,
      stockLabel: Decimal.zero,
    };
    for (final a in _accountsDistribution) {
      final t = a['type'] as String?;
      final amount = clampPositive((a['value'] as num?)?.toDouble() ?? 0.0);
      if (t == 'checking') {
        typeData[checkingLabel] = typeData[checkingLabel]! + amount;
      } else if (t == 'savings') {
        typeData[savingsLabel] = typeData[savingsLabel]! + amount;
      } else if (t == 'stock') {
        typeData[stockLabel] = typeData[stockLabel]! + amount;
      }
    }
    typeData.removeWhere((_, v) => v <= Decimal.zero);

    final drilled = _assetsDrillType != null;
    final drillLabel = switch (_assetsDrillType) {
      'checking' => checkingLabel,
      'savings' => savingsLabel,
      _ => stockLabel,
    };
    final Map<String, Decimal> drillData = {};
    final Map<String, String> drillColors = {};
    if (drilled) {
      if (_assetsDrillType == 'stock') {
        // Same treatment as the other account types: one slice per account.
        for (final account in _stockAccounts) {
          if (account.id == null) continue;
          final snapshot = _stockSnapshots[account.id];
          if (snapshot == null || snapshot.total <= Decimal.zero) continue;
          drillData[account.name] = snapshot.total;
          drillColors[account.name] = account.color;
        }
      } else {
        for (final a in _accountsDistribution) {
          if ((a['type'] as String?) != _assetsDrillType) continue;
          final name = a['name'] as String? ?? '';
          if (name.isEmpty) continue;
          drillData[name] =
              clampPositive((a['value'] as num?)?.toDouble() ?? 0.0);
          drillColors[name] = (a['color'] as String?) ?? '#1976D2';
        }
        drillData.removeWhere((_, v) => v <= Decimal.zero);
      }
    }

    return _buildPieChartCard(
      colors,
      Translator.t('dash_assets_distribution'),
      typeData,
      currency,
      maxCategories,
      itemColors: drilled ? drillColors : const {},
      drillTag: drilled ? drillLabel : null,
      drillData: drillData,
      showAll: _assetsShowAll,
      onSectionTap: (label) => _onAssetsSectionTap(label: label),
      onBack: _onAssetsBack,
    );
  }

  @override
  Widget build(BuildContext context) {
    final themeName =
        context.select<ThemeProvider, String>((t) => t.themeName);
    final colors = PeadraTheme.getColors(themeName);
    final currency = context.select<SettingsProvider, String>((s) => s.currency);
    final maxPieCategories =
        context.select<SettingsProvider, int>((s) => s.maxPieCategories);
    final lineChartDots =
        context.select<SettingsProvider, bool>((s) => s.lineChartDots);
    final isTagMode =
        context.select<SettingsProvider, bool>((s) => s.dashboardPieView == 'tags');
    final username = context.select<AuthProvider, String>((a) => a.username);

    if (_loading) {
      return Center(
        child: CircularProgressIndicator(color: colors.accent),
      );
    }

    final header = Text(
      Translator.t('dash_title', params: {'user': username}),
      style: TextStyle(
        fontSize: 28,
        fontWeight: FontWeight.bold,
        color: colors.text,
      ),
    );

    final statCards = _buildStatCards(colors, currency);

    final cashFlowSection = _buildCashFlowSection(colors);
    final expensePie = _buildPieChartCard(
      colors,
      _isCustomRange
          ? Translator.t('dash_expenses')
          : Translator.t('dash_this_month_expenses'),
      _monthlyExpenses,
      currency,
      maxPieCategories,
      itemColors: _tagColors,
      drillTag: _expenseDrillTag,
      drillData: _expenseDrillData,
      drillLoading: _expenseDrillLoading,
      showAll: _expenseShowAll,
      onSectionTap: isTagMode
          ? (tag) => _onPieSectionTap(isExpense: true, tag: tag)
          : null,
      onBack: () => _onPieBack(isExpense: true),
    );
    final incomePie = _buildPieChartCard(
      colors,
      _isCustomRange
          ? Translator.t('dash_income')
          : Translator.t('dash_this_month_incomes'),
      _monthlyIncomes,
      currency,
      maxPieCategories,
      itemColors: _tagColors,
      drillTag: _incomeDrillTag,
      drillData: _incomeDrillData,
      drillLoading: _incomeDrillLoading,
      showAll: _incomeShowAll,
      onSectionTap: isTagMode
          ? (tag) => _onPieSectionTap(isExpense: false, tag: tag)
          : null,
      onBack: () => _onPieBack(isExpense: false),
    );
    final assetsPie = _buildAssetsDistributionPieChart(
        colors, currency, maxPieCategories);

    final averageSection = _buildAverageSection(colors, currency);
    return LayoutBuilder(
      builder: (context, constraints) {
        // The total-assets card adapts to the layout that is actually
        // rendered (content width), not the window width: on a resized
        // desktop window the mobile layout is used, so the card must use
        // the mobile treatment too.
        final isNarrow = constraints.maxWidth <= 800;
        final totalAsset =
            _buildTotalAssetCard(colors, currency, isNarrow: isNarrow, username: username);
        if (constraints.maxWidth > 800) {
          return DashboardViewDesktop(
            header: header,
            totalAsset: totalAsset,
            statCards: statCards,
            cashFlowSection: cashFlowSection,
            expensePie: expensePie,
            incomePie: incomePie,
            assetsPie: assetsPie,
            averageSection: averageSection,
            colors: colors,
            cashFlowData: _cashFlowData,
            assetsHistory: _assetsHistory,
            showLineDots: lineChartDots,
          );
        } else {
          return DashboardViewMobile(
            totalAsset: totalAsset,
            statCards: statCards,
            cashFlowSection: cashFlowSection,
            expensePie: expensePie,
            incomePie: incomePie,
            assetsPie: assetsPie,
            averageSection: averageSection,
            colors: colors,
            cashFlowData: _cashFlowData,
            assetsHistory: _assetsHistory,
            showLineDots: lineChartDots,
          );
        }
      },
    );
  }

  /// Mobile/narrow hero: surface card containing the greeting at the top
  /// and the centered total-asset amount, with the stat-card shadow.
  Widget _buildTotalAssetBanner(PeadraColors colors, double? change,
      String amount, String username) {
    return Card(
      margin: EdgeInsets.zero,
      color: colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(bottom: Radius.circular(16)),
      ),
      child: SizedBox(
        width: double.infinity,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                Translator.t('dash_title', params: {'user': username}),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.bold,
                  color: colors.text,
                ),
              ),
              const SizedBox(height: 16),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: _RollingDigitsText(
                  amount,
                  TextStyle(
                    fontSize: 30,
                    fontWeight: FontWeight.bold,
                    color: colors.accent,
                  ),
                ),
              ),
              if (change != null) ...[
                const SizedBox(height: 4),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildChangeIndicator(change, colors, color: colors.text),
                    const SizedBox(width: 4),
                    Text(
                      Translator.t('dash_last_month'),
                      style: TextStyle(fontSize: 12, color: colors.text),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTotalAssetCard(PeadraColors colors, String currency,
      {required bool isNarrow, required String username}) {
    final totalChange = _changePct(_totalAssets, _previousTotalAssetsMonthAgo);
    final formattedAmount = CurrencyService.formatAmount(_totalAssets, currency);
    if (isNarrow) {
      return _buildTotalAssetBanner(
          colors, totalChange, formattedAmount, username);
    }
    return Card(
      color: colors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  Translator.t('dash_total_assets'),
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.textSecondary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                if (totalChange != null)
                  _buildChangeIndicator(totalChange, colors),
              ],
            ),
            const SizedBox(height: 8),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: _RollingDigitsText(
                formattedAmount,
                TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.bold,
                  color: colors.accent,
                ),
              ),
            ),
          ],
        ),
      ),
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
      charWidgets.add(ClipRect(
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
      ));
    }
    // Per-character Text boxes skip kerning; for amounts the difference
    // is invisible.
    return Row(mainAxisSize: MainAxisSize.min, children: charWidgets);
  }
}
