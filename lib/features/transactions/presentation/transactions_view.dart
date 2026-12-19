import 'dart:async';
import 'dart:math' show max, pi;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:decimal/decimal.dart';
import 'package:provider/provider.dart';

import '../../../core/i18n/translator.dart';
import '../../../core/providers/theme_provider.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../core/database/database_manager.dart';
import '../../../core/models/transaction.dart';
import '../../../core/models/account.dart';
import '../../../core/models/tag.dart';
import '../../../core/models/recurring_transaction.dart';
import '../../../core/theme/peadra_colors.dart';
import 'widgets/transaction_modal.dart';
import 'recurring_view.dart';
import '../../../shared/widgets/peadra_notification.dart';
import '../../../shared/widgets/peadra_modal.dart';
import '../../../shared/widgets/tag_chip.dart';
import '../../../shared/widgets/appear_animation.dart';
import '../../../core/services/currency_service.dart';
import '../../../core/responsive/responsive_layout.dart';
import '../../../core/utils/transfer_texts.dart';
import '../../../core/utils/safe_insets.dart';
import '../../dashboard/presentation/dashboard_shell.dart';

class _DisplayItem {
  final TransactionWithDetails? transaction;
  final TransactionWithDetails? pairedTransaction;
  final String? sourceName;
  final String? destName;

  const _DisplayItem.single(this.transaction)
    : pairedTransaction = null,
      sourceName = null,
      destName = null;

  const _DisplayItem.transfer(
    this.transaction,
    this.pairedTransaction,
    this.sourceName,
    this.destName,
  );

  bool get isMergedTransfer => pairedTransaction != null;
}

enum _PinnedFilter { all, only, except }

class TransactionsView extends StatefulWidget {
  final VoidCallback? onDataChanged;

  const TransactionsView({super.key, this.onDataChanged});

  @override
  State<TransactionsView> createState() => _TransactionsViewState();
}

class _TransactionsViewState extends State<TransactionsView> {
  final _db = DatabaseManager.instance;
  final _tagScrollController = ScrollController();
  final _accountScrollController = ScrollController();
  List<_DisplayItem> _displayItems = [];
  // Cached splits computed once in _loadTransactions (single today stamp,
  // single pass) instead of O(2n)+DateTime.parse per row per build.
  List<_DisplayItem> _upcoming = [];
  List<_DisplayItem> _current = [];
  List<Account> _accounts = [];
  List<Tag> _tags = [];
  // Tag/account chip colors parsed once when the lists load, not per chip
  // per build.
  final Map<String, Color> _tagColors = {};
  final Map<String, Color> _accountColors = {};
  bool _loading = true;
  bool _showUpcoming = false;
  String _searchQuery = '';
  final _searchController = TextEditingController();
  _PinnedFilter _pinnedFilter = _PinnedFilter.all;
  final Set<String> _selectedTagIds = {};
  final Set<String> _selectedAccountIds = {};
  int _displayLimit = 30;
  bool _hasMore = true;
  // Rows already fetched for the current filter set (Load more / Load all
  // results). Plain refreshes — sync pushes, edit/delete reloads, settings
  // changes — keep at least this many rows so loaded pages survive; filter
  // changes start over at the display limit.
  // Rows already fetched for the current filter set (Load more / Load all
  // results). Plain refreshes — sync pushes, edit/delete reloads, settings
  // changes — keep at least this many rows so loaded pages survive; filter
  // changes start over at the display limit. It is also the offset of the
  // next "Load more" fetch, so rows are never fetched twice.
  int _loadedRowCount = 0;
  String? _lastFilterSignature;
  // Bumped each time the view is re-entered after having been left; row
  // entrance animations key on it to replay on refocus while the cached
  // rows stay in memory (see LazyKeepAliveStack).
  int _appearEpoch = 0;
  ValueNotifier<int>? _activationSignal;
  int? _lastReplayAt;
  Timer? _searchDebounce;
  StreamSubscription<void>? _remoteDataSub;

  @override
  void initState() {
    super.initState();
    _loadData();
    _remoteDataSub = DatabaseManager.instance.onRemoteDataApplied.listen((_) {
      _loadData();
    });
    // The shell re-shows this cached view instead of remounting it (keep-
    // alive stack); listen so rows replay their entrance on every refocus.
    // This view always sits at slot 1 of the shell's views list.
    final signal = LazyKeepAliveStack.activationSignals[1];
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
    if (mounted) setState(() => _appearEpoch++);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // watch (not read): subscribes so this fires when the limit changes.
    final limit = context.watch<SettingsProvider>().displayLimit;
    if (limit != _displayLimit) {
      _displayLimit = limit;
      _loadTransactions();
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    _remoteDataSub?.cancel();
    _activationSignal?.removeListener(_onViewReactivated);
    _tagScrollController.dispose();
    _accountScrollController.dispose();
    super.dispose();
  }

  static final _toPattern = RegExp(r'^Transfer to (.+)$', caseSensitive: false);
  static final _fromPattern = RegExp(
    r'^Transfer from (.+)$',
    caseSensitive: false,
  );

  /// The text a transfer leg is paired on. Prefer notes, but fall back to the
  /// description when notes is missing or empty (older/synced rows).
  static String _legText(TransactionWithDetails txn) {
    final notes = (txn.notes ?? '').trim();
    return notes.isNotEmpty ? notes : (txn.descriptionName ?? '').trim();
  }

  List<_DisplayItem> _mergeTransfers(List<TransactionWithDetails> txns) {
    final consumed = <String>{};
    final result = <_DisplayItem>[];

    final byDateAccount = <String, List<int>>{};
    for (var i = 0; i < txns.length; i++) {
      final t = txns[i];
      (byDateAccount['${t.date}|${t.accountName}'] ??= []).add(i);
    }

    for (var i = 0; i < txns.length; i++) {
      if (consumed.contains(txns[i].id)) continue;
      final txn = txns[i];
      final desc = _legText(txn);

      final toMatch = _toPattern.firstMatch(desc);
      final fromMatch = _fromPattern.firstMatch(desc);

      if (toMatch != null) {
        final destAccountName = toMatch.group(1)!;
        final candidates =
            byDateAccount['${txn.date}|$destAccountName'] ?? const <int>[];
        final paired = _findPaired(candidates, i, txns, consumed, _fromPattern);
        if (paired != null) {
          consumed.add(txn.id!);
          consumed.add(paired.id!);
          // txn is the source leg ("Transfer to ..."), paired the dest leg.
          // Either account may be gone (deleted) — recover its name from the
          // other leg's description text.
          final ends = transferEndsForPair(
            sourceAccountName: txn.accountName,
            destAccountName: paired.accountName,
            sourceLegText: desc,
            destLegText: _legText(paired),
          );
          result.add(
            _DisplayItem.transfer(txn, paired, ends.source, ends.dest),
          );
        } else {
          result.add(_DisplayItem.single(txn));
        }
      } else if (fromMatch != null) {
        final srcAccountName = fromMatch.group(1)!;
        final candidates =
            byDateAccount['${txn.date}|$srcAccountName'] ?? const <int>[];
        final paired = _findPaired(candidates, i, txns, consumed, _toPattern);
        if (paired != null) {
          consumed.add(txn.id!);
          consumed.add(paired.id!);
          // paired is the source leg ("Transfer to ..."), txn the dest leg.
          // Either account may be gone (deleted) — recover its name from the
          // other leg's description text.
          final ends = transferEndsForPair(
            sourceAccountName: paired.accountName,
            destAccountName: txn.accountName,
            sourceLegText: _legText(paired),
            destLegText: desc,
          );
          result.add(
            _DisplayItem.transfer(paired, txn, ends.source, ends.dest),
          );
        } else {
          result.add(_DisplayItem.single(txn));
        }
      } else {
        result.add(_DisplayItem.single(txn));
      }
    }

    return result;
  }

  /// Orders by day (newest first), then by last edit (newest first), so a
  /// brand-new or just-edited transaction tops its day. Falls back to id for
  /// stability. Parses timestamps so legacy `CURRENT_TIMESTAMP` rows
  /// ("YYYY-MM-DD HH:MM:SS") compare correctly against ISO rows.
  static int _compareByDayThenEdit(
    TransactionWithDetails a,
    TransactionWithDetails b,
  ) {
    final dateCmp = b.date.compareTo(a.date);
    if (dateCmp != 0) return dateCmp;
    final editCmp = _lastEditOf(b).compareTo(_lastEditOf(a));
    if (editCmp != 0) return editCmp;
    return (b.id ?? '').compareTo(a.id ?? '');
  }

  static DateTime _lastEditOf(TransactionWithDetails t) =>
      DateTime.tryParse(t.updatedAt ?? '') ??
      DateTime.tryParse(t.createdAt ?? '') ??
      DateTime.fromMillisecondsSinceEpoch(0);

  /// Stable identity for de-duplicating load-more pages: the single id, or an
  /// order-independent pair of ids for a merged transfer.
  static String _displayKey(_DisplayItem item) {
    final a = item.transaction?.id ?? '';
    final b = item.pairedTransaction?.id ?? '';
    return a.compareTo(b) <= 0 ? '$a|$b' : '$b|$a';
  }

  TransactionWithDetails? _findPaired(
    List<int> candidates,
    int i,
    List<TransactionWithDetails> txns,
    Set<String> consumed,
    RegExp matchPattern,
  ) {
    for (final j in candidates) {
      if (j <= i || consumed.contains(txns[j].id)) continue;
      final other = txns[j];
      final otherDesc = _legText(other);
      if (matchPattern.hasMatch(otherDesc)) {
        return other;
      }
    }
    return null;
  }

  Future<void> _loadData() async {
    await _db.generateDueRecurring();
    final results = await Future.wait([_db.getAllAccounts(), _db.getAllTags()]);

    if (mounted) {
      setState(() {
        _accounts = results[0] as List<Account>;
        _tags = results[1] as List<Tag>;
        _refreshChipColors();
      });
    }
    await _loadTransactions();
  }

  static Color _parseHexColor(
    String? hex, [
    Color fallback = const Color(0xFF1976D2),
  ]) {
    if (hex == null || hex.isEmpty) return fallback;
    try {
      return Color(int.parse(hex.replaceFirst('#', '0xFF')));
    } catch (_) {
      return fallback;
    }
  }

  void _refreshChipColors() {
    _tagColors.clear();
    for (final tag in _tags) {
      if (tag.id != null) _tagColors[tag.id!] = _parseHexColor(tag.color);
    }
    _accountColors.clear();
    for (final acct in _accounts) {
      if (acct.id != null) {
        _accountColors[acct.id!] = _parseHexColor(acct.color);
      }
    }
  }

  /// Partitions [items] into upcoming (date after today) vs current in a
  /// single pass with one today stamp and one parse per transaction.
  void _refreshSplits(List<_DisplayItem> items) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final upcoming = <_DisplayItem>[];
    final current = <_DisplayItem>[];
    for (final item in items) {
      final txn = item.transaction;
      var isUpcoming = false;
      if (txn != null && txn.date.isNotEmpty) {
        final date = DateTime.tryParse(txn.date);
        if (date != null) {
          isUpcoming = DateTime(date.year, date.month, date.day).isAfter(today);
        }
      }
      if (isUpcoming) {
        upcoming.add(item);
      } else {
        current.add(item);
      }
    }
    _upcoming = upcoming;
    _current = current;
  }

  Future<void> _loadTransactions({
    bool loadMore = false,
    bool loadAll = false,
  }) async {
    final signature = _filterSignature();
    final sameFilters = signature == _lastFilterSignature;
    final fetchOffset = loadMore ? _loadedRowCount : 0;
    final limit = loadAll
        ? null
        : (loadMore
              ? _displayLimit
              : max(_displayLimit, sameFilters ? _loadedRowCount : 0));
    var txns = await _db.getTransactions(
      limit: limit,
      offset: fetchOffset,
      searchQuery: _searchQuery,
      accountIds: _selectedAccountIds.isEmpty ? null : _selectedAccountIds,
      tagIds: _selectedTagIds.isEmpty ? null : _selectedTagIds,
      pinned: switch (_pinnedFilter) {
        _PinnedFilter.all => null,
        _PinnedFilter.only => true,
        _PinnedFilter.except => false,
      },
    );

    final rawCount = txns.length;

    // The counterpart leg of a visible transfer may not be on the current
    // page (or may be filtered out by the account selection), which would
    // render one transfer as two plain rows. Fetch every missing counterpart
    // by (account, date, opposite type) so the pair always merges.
    final accountIdByName = <String, String>{};
    for (final a in _accounts) {
      if (a.id != null) accountIdByName.putIfAbsent(a.name, () => a.id!);
    }
    final needed =
        <({String accountId, String date, String type}), Set<String>>{};
    for (final txn in txns) {
      final desc = _legText(txn);
      final toM = _toPattern.firstMatch(desc);
      final fromM = _fromPattern.firstMatch(desc);
      String? pairedName;
      String neededType;
      if (toM != null) {
        pairedName = toM.group(1)!;
        neededType = 'income';
      } else if (fromM != null) {
        pairedName = fromM.group(1)!;
        neededType = 'expense';
      } else {
        continue;
      }
      final pairedId = accountIdByName[pairedName];
      final ownName = txn.accountName;
      if (pairedId == null || ownName == null || txn.date.isEmpty) continue;
      needed
          .putIfAbsent((
            accountId: pairedId,
            date: txn.date,
            type: neededType,
          ), () => <String>{})
          .add(ownName);
    }

    if (needed.isNotEmpty) {
      final paired = await _db.getTransactionsByKeys(needed.keys);
      // getTransactionsByKeys matches on (account, date, type) only, so it
      // also returns plain non-transfer transactions sharing the same date
      // and type. Keep only genuine transfer halves whose text points back at
      // a visible leg's account.
      final existingIds = {for (final t in txns) t.id};
      txns = [
        ...txns,
        ...paired.where((p) {
          if (existingIds.contains(p.id)) return false;
          final desc = _legText(p);
          final ref =
              _toPattern.firstMatch(desc)?.group(1) ??
              _fromPattern.firstMatch(desc)?.group(1);
          if (ref == null || p.accountId == null) return false;
          final key = (
            accountId: p.accountId!,
            date: p.date,
            type: p.transactionType,
          );
          return needed[key]?.contains(ref) ?? false;
        }),
      ];
    }

    // Day-grouped, last-edited-first ordering. SQL already orders this way,
    // but paired halves are appended after the main fetch and legacy rows mix
    // timestamp formats, so re-sort here with parsed timestamps.
    txns.sort(_compareByDayThenEdit);

    if (mounted) {
      setState(() {
        final newItems = _mergeTransfers(
          txns,
        ).where(_matchesPinnedFilter).toList();
        if (loadMore) {
          // A load-more page can re-return a transfer half already shown; drop
          // items whose pair/single key is already displayed.
          final seen = {for (final item in _displayItems) _displayKey(item)};
          _displayItems.addAll(
            newItems.where((item) => seen.add(_displayKey(item))),
          );
        } else {
          _displayItems = newItems;
        }
        _refreshSplits(_displayItems);
        _loadedRowCount = fetchOffset + rawCount;
        _lastFilterSignature = signature;
        _hasMore = !loadAll && limit != null && rawCount == limit;
        _loading = false;
      });
    }
  }

  String _filterSignature() =>
      '${_pinnedFilter.name}|$_searchQuery|${_selectedTagIds.toList()..sort()}'
      '|${_selectedAccountIds.toList()..sort()}';

  /// A transfer's pin lives on its source leg, which the SQL pin filter may
  /// exclude; the counterpart fetch can still bring it back into a merged
  /// item, so the visible pin mode is enforced once more after merging.
  bool _matchesPinnedFilter(_DisplayItem item) {
    if (_pinnedFilter == _PinnedFilter.all) return true;
    final isPinned = item.transaction?.pinned ?? false;
    return _pinnedFilter == _PinnedFilter.only ? isPinned : !isPinned;
  }

  void _cyclePinnedFilter() {
    setState(() {
      _pinnedFilter = switch (_pinnedFilter) {
        _PinnedFilter.all => _PinnedFilter.only,
        _PinnedFilter.only => _PinnedFilter.except,
        _PinnedFilter.except => _PinnedFilter.all,
      };
    });
    _loadTransactions();
  }

  void _clearSearch() {
    _searchDebounce?.cancel();
    _searchController.clear();
    _searchQuery = '';
    _loadTransactions();
  }

  void _showTransactionModal({
    TransactionWithDetails? editTxn,
    TransactionWithDetails? editPairedTxn,
    RecurringTransactionWithDetails? editRecurring,
  }) async {
    final accounts = await _db.getAllAccounts();
    final stocks = await _db.getStockAccounts();
    final transferAccounts = [...accounts, ...stocks];
    if (!mounted) return;

    final modal = TransactionModal(
      accounts: accounts,
      transferAccounts: transferAccounts,
      onSave: (data) => _handleSave(
        data,
        editTxn: editTxn,
        editPairedTxn: editPairedTxn,
        editRecurring: editRecurring,
      ),
      editTransaction: editTxn,
      editPairedTransaction: editPairedTxn,
      editRecurring: editRecurring,
      transactionType:
          editTxn?.transactionType ??
          editRecurring?.transactionType ??
          'expense',
      defaultRecurring: editRecurring != null,
    );

    showPeadraModal(context: context, builder: (_) => modal);
  }

  Future<void> _handleSave(
    Map<String, dynamic> data, {
    TransactionWithDetails? editTxn,
    TransactionWithDetails? editPairedTxn,
    RecurringTransactionWithDetails? editRecurring,
  }) async {
    final isTransfer = data['transaction_type'] == 'transfer';
    final tagId = data['tag_id'] as String?;
    final isRecurring = data['is_recurring'] == true;

    if (editRecurring != null) {
      // Update the recurring template (affects all future occurrences)
      await _db.updateRecurringTransaction(
        editRecurring.id!,
        description: data['description'],
        amount: data['amount'],
        transactionType: data['transaction_type'],
        currency: data['currency'],
        frequency: data['frequency'],
        interval: data['interval'],
        dayOfWeek: data['day_of_week'],
        dayOfMonth: data['day_of_month'],
        startDate: data['start_date'],
        endDate: data['end_date'],
        clearEndDate: data['end_date'] == null,
        accountId:
            data['source_id'] as String? ?? data['category_id'] as String?,
        destAccountId: isTransfer ? data['dest_id'] as String? : null,
        tagId: tagId,
        clearTag: tagId == null,
        notes: data['notes'],
      );
      if (mounted) {
        PeadraNotification.show(
          context,
          message: Translator.t('msg_recurring_modified'),
        );
      }
    } else if (editTxn != null) {
      // Update existing
      if (isTransfer) {
        final srcId = data['source_id'] as String;
        final destId = data['dest_id'] as String;
        final srcName = data['source_name'] as String;
        final destName = data['dest_name'] as String;
        final amount = data['amount'] as Decimal;
        final date = data['date'] as String;

        if (editPairedTxn != null) {
          await _db.deleteTransaction(editTxn.id!);
          await _db.deleteTransaction(editPairedTxn.id!);
        } else {
          await _db.deleteTransaction(editTxn.id!);
        }

        final srcCurrency = await _db.getAccountCurrency(srcId);
        final destCurrency = await _db.getAccountCurrency(destId);

        Decimal destAmount = amount;
        if (srcCurrency != null &&
            destCurrency != null &&
            srcCurrency != destCurrency) {
          final rate = await _db.getExchangeRate(srcCurrency, destCurrency);
          if (rate != null) {
            destAmount = amount * Decimal.parse(rate.toString());
          }
        }

        final newSrcId = await _db.addTransaction(
          date: date,
          amount: amount,
          description: 'Transfer to $destName',
          transactionType: 'expense',
          currency: srcCurrency ?? 'EUR',
          accountId: srcId,
          notes: 'Transfer to $destName',
        );
        final newDestId = await _db.addTransaction(
          date: date,
          amount: destAmount,
          description: 'Transfer from $srcName',
          transactionType: 'income',
          currency: destCurrency ?? 'EUR',
          accountId: destId,
          notes: 'Transfer from $srcName',
        );
        // Editing one occurrence of a recurring transfer must keep both legs
        // linked so generation does not recreate the date as a duplicate.
        final recurringId = editTxn.recurringId ?? editPairedTxn?.recurringId;
        if (recurringId != null) {
          if (newSrcId != null) {
            await _db.setTransactionRecurringId(newSrcId, recurringId);
          }
          if (newDestId != null) {
            await _db.setTransactionRecurringId(newDestId, recurringId);
          }
        }
        // The pair is recreated from scratch; carry the pin to the new
        // source leg so it doesn't silently disappear on edit.
        if (newSrcId != null &&
            (editTxn.pinned || (editPairedTxn?.pinned ?? false))) {
          await _db.setTransactionPinned(newSrcId, true);
        }
      } else {
        await _db.updateTransaction(
          editTxn.id!,
          date: data['date'],
          amount: data['amount'],
          description: data['description'],
          transactionType: data['transaction_type'],
          notes: data['notes'],
          currency: data['currency'],
          accountId: data['category_id'],
          tagId: tagId,
          clearTag: tagId == null,
        );
      }
      if (mounted) {
        PeadraNotification.show(
          context,
          message: Translator.t('msg_transaction_modified'),
        );
      }
    } else if (isRecurring) {
      // Create a recurring template (occurrences materialize via generation)
      await _db.addRecurringTransaction(
        description: data['description'],
        amount: data['amount'],
        transactionType: data['transaction_type'],
        currency: data['currency'],
        frequency: data['frequency'],
        interval: data['interval'],
        dayOfWeek: data['day_of_week'],
        dayOfMonth: data['day_of_month'],
        startDate: data['start_date'],
        endDate: data['end_date'],
        accountId:
            data['source_id'] as String? ?? data['category_id'] as String?,
        destAccountId: isTransfer ? data['dest_id'] as String? : null,
        tagId: tagId,
        notes: data['notes'],
      );
      await _db.generateDueRecurring();
      if (mounted) {
        PeadraNotification.show(
          context,
          message: Translator.t('msg_recurring_added'),
        );
      }
    } else if (isTransfer) {
      // Create transfer
      final srcId = data['source_id'] as String;
      final destId = data['dest_id'] as String;
      final amount = data['amount'] as Decimal;
      final date = data['date'] as String;
      final srcName = data['source_name'] as String;
      final destName = data['dest_name'] as String;

      // Get account currencies
      final srcCurrency = await _db.getAccountCurrency(srcId);
      final destCurrency = await _db.getAccountCurrency(destId);

      Decimal destAmount = amount;
      if (srcCurrency != null &&
          destCurrency != null &&
          srcCurrency != destCurrency) {
        final rate = await _db.getExchangeRate(srcCurrency, destCurrency);
        if (rate != null) {
          destAmount = amount * Decimal.parse(rate.toString());
        }
      }

      // Create source transaction (expense)
      await _db.addTransaction(
        accountId: srcId,
        date: date,
        amount: amount,
        description: 'Transfer to $destName',
        transactionType: 'expense',
        currency: srcCurrency,
        notes: 'Transfer to $destName',
      );

      // Create destination transaction (income) with converted amount
      await _db.addTransaction(
        accountId: destId,
        date: date,
        amount: destAmount,
        description: 'Transfer from $srcName',
        transactionType: 'income',
        currency: destCurrency,
        notes: 'Transfer from $srcName',
      );

      if (mounted) {
        PeadraNotification.show(
          context,
          message: Translator.t('msg_transfer_completed'),
        );
      }
    } else {
      // Create regular transaction
      await _db.addTransaction(
        accountId: data['category_id'] as String?,
        tagId: tagId,
        date: data['date'],
        amount: data['amount'],
        description: data['description'],
        transactionType: data['transaction_type'],
        currency: data['currency'],
        notes: data['notes'],
      );

      if (mounted) {
        PeadraNotification.show(
          context,
          message: Translator.t('msg_transaction_added'),
        );
      }
    }

    _loadTransactions();
    widget.onDataChanged?.call();
  }

  Future<bool> _deleteTransaction(TransactionWithDetails txn) async {
    final themeName = context.read<ThemeProvider>().themeName;
    final colors = PeadraTheme.getColors(themeName);

    if (txn.recurringId != null) {
      final scope = await showPeadraModal<String>(
        context: context,
        builder: (ctx) => PeadraModal(
          title: Text(
            Translator.t('rec_scope_title'),
            style: TextStyle(color: colors.text),
          ),
          content: Text(
            Translator.t('rec_scope_message'),
            style: TextStyle(color: colors.textSecondary),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, null),
              child: Text(Translator.t('btn_cancel')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'this'),
              child: Text(Translator.t('rec_delete_this')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'all'),
              child: Text(
                Translator.t('rec_delete_all'),
                style: TextStyle(color: colors.error),
              ),
            ),
          ],
        ),
      );
      if (scope == null || !mounted) return false;

      if (scope == 'all') {
        await _db.deleteRecurringTransaction(
          txn.recurringId!,
          deleteOccurrences: true,
        );
      } else {
        await _db.deleteRecurringOccurrence(txn.recurringId!, txn.date);
        await _db.markRecurringOccurrenceDeleted(txn.recurringId!, txn.date);
      }
      if (mounted) {
        PeadraNotification.show(
          context,
          message: scope == 'all'
              ? Translator.t('msg_recurring_deleted')
              : Translator.t('msg_recurring_occurrence_deleted'),
        );
      }
      _loadTransactions();
      widget.onDataChanged?.call();
      return false;
    }

    final confirmed = await showPeadraModal<bool>(
      context: context,
      builder: (ctx) => PeadraModal(
        title: Text(
          Translator.t('btn_delete'),
          style: TextStyle(color: colors.text),
        ),
        content: Text(
          Translator.t('msg_confirm_delete'),
          style: TextStyle(color: colors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(Translator.t('btn_cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              Translator.t('btn_delete'),
              style: TextStyle(color: colors.error),
            ),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await _db.deleteTransaction(txn.id!);
      if (mounted) {
        PeadraNotification.show(
          context,
          message: Translator.t('msg_transaction_deleted'),
        );
      }
      _loadTransactions();
      widget.onDataChanged?.call();
    }
    return confirmed == true;
  }

  Future<void> _editTransaction(
    TransactionWithDetails txn, {
    TransactionWithDetails? pairedTxn,
  }) async {
    final recurringId = txn.recurringId;
    if (recurringId == null) {
      _showTransactionModal(editTxn: txn, editPairedTxn: pairedTxn);
      return;
    }

    final colors = PeadraTheme.getColors(
      context.read<ThemeProvider>().themeName,
    );
    final scope = await showPeadraModal<String>(
      context: context,
      builder: (ctx) => PeadraModal(
        title: Text(
          Translator.t('rec_scope_title'),
          style: TextStyle(color: colors.text),
        ),
        content: Text(
          Translator.t('rec_scope_message'),
          style: TextStyle(color: colors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, null),
            child: Text(Translator.t('btn_cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'this'),
            child: Text(Translator.t('rec_edit_this')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'all'),
            child: Text(Translator.t('rec_edit_all')),
          ),
        ],
      ),
    );
    if (scope == null || !mounted) return;

    if (scope == 'this') {
      _showTransactionModal(editTxn: txn, editPairedTxn: pairedTxn);
    } else {
      final rec = await _db.getRecurringTransaction(recurringId);
      if (rec != null) {
        _showTransactionModal(editRecurring: rec);
      }
    }
  }

  String _recurringFrequencyLabel(String? frequency) {
    switch (frequency) {
      case 'daily':
        return Translator.t('rec_freq_daily');
      case 'weekly':
        return Translator.t('rec_freq_weekly');
      case 'monthly':
        return Translator.t('rec_freq_monthly');
      case 'yearly':
        return Translator.t('rec_freq_yearly');
      default:
        return '';
    }
  }

  void _showTransactionPreview(
    TransactionWithDetails txn, {
    TransactionWithDetails? pairedTxn,
  }) async {
    final themeName = context.read<ThemeProvider>().themeName;
    final colors = PeadraTheme.getColors(themeName);
    final currency = context.read<SettingsProvider>().currency;
    final displayCurrency =
        (txn.accountCurrency != null && txn.accountCurrency!.isNotEmpty)
        ? txn.accountCurrency!
        : (txn.currency.isNotEmpty ? txn.currency : currency);

    // A transfer is stored as two plain legs (expense/income) linked only by
    // their description text, so the raw type alone would show a leg as an
    // expense/income here.
    final isTransfer =
        txn.transactionType == 'transfer' ||
        pairedTxn != null ||
        isTransferText(_legText(txn));
    final isIncome = !isTransfer && txn.transactionType == 'income';
    final bgColor = isIncome
        ? colors.incomeBg
        : isTransfer
        ? colors.transferBg
        : colors.expenseBg;
    final iconColor = isIncome
        ? colors.incomeIcon
        : isTransfer
        ? colors.transferIcon
        : colors.expenseIcon;
    final icon = isIncome
        ? Icons.arrow_outward
        : isTransfer
        ? Icons.swap_horiz
        : Icons.south_east;
    final sign = isIncome
        ? '+'
        : isTransfer
        ? ''
        : '-';

    // With a pair, txn is the source leg and pairedTxn the dest leg; without
    // one, resolve what we can from the leg's own text. Either account may
    // be deleted — fall back to names parsed from the description texts.
    final pairEnds = pairedTxn == null
        ? transferEndsForSingle(
            ownAccountName: txn.accountName,
            text: _legText(txn),
          )
        : transferEndsForPair(
            sourceAccountName: txn.accountName,
            destAccountName: pairedTxn.accountName,
            sourceLegText: _legText(txn),
            destLegText: _legText(pairedTxn),
          );
    final title = transferTitle(
      source: pairEnds.source,
      dest: pairEnds.dest,
      template: Translator.t('trans_transfer_from_to'),
      fallback: txn.descriptionName ?? '-',
    );

    bool pinned = txn.pinned;

    // Pin toggle: [setSheetState] may be null once the sheet is being torn
    // down; the DB write still happens.
    void togglePin(StateSetter? setSheetState) async {
      final newValue = !pinned;
      await _db.setTransactionPinned(txn.id!, newValue);
      if (setSheetState != null) setSheetState(() => pinned = newValue);
      _loadTransactions();
    }

    Widget pinIcon(StateSetter? setSheetState) => IconButton(
      visualDensity: VisualDensity.compact,
      icon: Icon(
        pinned ? Icons.push_pin : Icons.push_pin_outlined,
        color: pinned ? colors.accent : colors.placeholderColor,
        size: 20,
      ),
      tooltip: Translator.t(pinned ? 'btn_unpin' : 'btn_pin'),
      onPressed: () => togglePin(setSheetState),
    );

    List<Widget> buildPreviewRows(StateSetter setSheetState) => <Widget>[
      Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(icon, color: iconColor, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                color: colors.text,
                fontWeight: FontWeight.w600,
                fontSize: 16,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          pinIcon(setSheetState),
        ],
      ),
      const SizedBox(height: 20),
      _previewRow(
        Translator.t('trans_account'),
        txn.accountName ?? '-',
        colors,
      ),
      _previewRow(
        Translator.t('trans_type'),
        isIncome
            ? Translator.t('trans_income')
            : isTransfer
            ? Translator.t('trans_transfer')
            : Translator.t('trans_expense'),
        colors,
      ),
      _previewRow(
        Translator.t('trans_date'),
        Translator.formatDate(
          txn.date,
          compact: ResponsiveLayout.isPhone(context),
        ),
        colors,
      ),
      _previewRow(
        Translator.t('trans_amount'),
        '$sign${CurrencyService.formatAmount(txn.amount, displayCurrency)}',
        colors,
        valueColor: isIncome
            ? colors.success
            : isTransfer
            ? colors.transferColor
            : colors.error,
      ),
      if (pairedTxn != null) ...[
        _previewRow(
          '${Translator.t('trans_amount')} (${pairedTxn.accountName ?? '-'})',
          '+${CurrencyService.formatAmount(pairedTxn.amount, displayCurrency)}',
          colors,
          valueColor: colors.success,
        ),
      ],
      if (txn.tagName != null)
        _previewRow(
          Translator.t('trans_tag'),
          txn.tagName!,
          colors,
          valueColor: Color(
            int.parse((txn.tagColor ?? '#1976D2').replaceFirst('#', '0xFF')),
          ),
        ),
      if (txn.notes != null && txn.notes!.isNotEmpty)
        _previewRow(Translator.t('trans_notes'), txn.notes!, colors),
    ];

    final isPhone = ResponsiveLayout.isPhone(context);

    if (isPhone) {
      await showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (ctx) => Padding(
          // The keyboard shrinks the sheet from the outside instead of
          // leaving dead space inside it (see PeadraModal).
          padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
          child: ConstrainedBox(
            // A tall sheet would otherwise slide under the status bar: cap it
            // so its header stays visible and the content scrolls instead.
            constraints: BoxConstraints(maxHeight: maxSheetHeight(ctx)),
            child: Container(
              decoration: BoxDecoration(
                color: colors.surface,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(20),
                ),
              ),
              padding: EdgeInsets.fromLTRB(
                24,
                12,
                24,
                // Keep the content clear of the system bar not covered by
                // the keyboard (see residualBottomInset).
                4 + residualBottomInset(ctx),
              ),
              child: SafeArea(
                // The bottom is handled by the paddings above.
                bottom: false,
                child: StatefulBuilder(
                  // Local sheet state: pinning rebuilds the icon without
                  // closing the sheet.
                  builder: (ctx, setSheetState) => Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Grabber outside the scroll so dragging it dismisses
                      // the sheet even while the content is scrolled.
                      Center(
                        child: Container(
                          width: 40,
                          height: 4,
                          decoration: BoxDecoration(
                            color: colors.placeholderColor.withValues(
                              alpha: 0.3,
                            ),
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Flexible(
                        child: SingleChildScrollView(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              ...buildPreviewRows(setSheetState),
                              const SizedBox(height: 20),
                              Row(
                                children: [
                                  Expanded(
                                    child: OutlinedButton(
                                      onPressed: () async {
                                        Navigator.pop(ctx);
                                        final deleted =
                                            await _deleteTransaction(txn);
                                        if (deleted && pairedTxn != null) {
                                          await _db.deleteTransaction(
                                            pairedTxn.id!,
                                          );
                                        }
                                        _loadTransactions();
                                        widget.onDataChanged?.call();
                                      },
                                      style: OutlinedButton.styleFrom(
                                        foregroundColor: colors.error,
                                        side: BorderSide(color: colors.error),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 12,
                                        ),
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                        visualDensity: VisualDensity.compact,
                                      ),
                                      child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Text(
                                          Translator.t('btn_delete'),
                                          maxLines: 1,
                                          softWrap: false,
                                          style: const TextStyle(fontSize: 13),
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: FilledButton(
                                      onPressed: () {
                                        Navigator.pop(ctx);
                                        _editTransaction(
                                          txn,
                                          pairedTxn: pairedTxn,
                                        );
                                      },
                                      style: FilledButton.styleFrom(
                                        backgroundColor: colors.accent,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 12,
                                        ),
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                        visualDensity: VisualDensity.compact,
                                      ),
                                      child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Text(
                                          Translator.t('btn_edit'),
                                          maxLines: 1,
                                          softWrap: false,
                                          style: TextStyle(
                                            fontSize: 13,
                                            color: colors.text,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      return;
    }

    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.surface,
        contentPadding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
        actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        content: SizedBox(
          width: 400,
          child: StatefulBuilder(
            builder: (ctx, setSheetState) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: buildPreviewRows(setSheetState),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(Translator.t('btn_cancel')),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              final deleted = await _deleteTransaction(txn);
              if (deleted && pairedTxn != null) {
                await _db.deleteTransaction(pairedTxn.id!);
              }
              _loadTransactions();
              widget.onDataChanged?.call();
            },
            child: Text(
              Translator.t('btn_delete'),
              style: TextStyle(color: colors.error),
            ),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              _editTransaction(txn, pairedTxn: pairedTxn);
            },
            style: FilledButton.styleFrom(backgroundColor: colors.accent),
            child: Text(Translator.t('btn_edit')),
          ),
        ],
      ),
    );
  }

  Widget _previewRow(
    String label,
    String value,
    PeadraColors colors, {
    Color? valueColor,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 100,
            child: Text(
              label,
              style: TextStyle(color: colors.textSecondary, fontSize: 13),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                color: valueColor ?? colors.text,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Subtle, clearly-visible tint for upcoming rows on both light and dark
  /// themes: a faint blue on light surfaces, a slightly lighter blue on dark.
  Color _upcomingBackground(PeadraColors colors) => Color.alphaBlend(
    const Color(0xFF60A5FA).withValues(alpha: 0.16),
    colors.surface,
  );

  /// Cycles All → only pinned → all but pinned. The icon mirrors the mode:
  /// outlined pin, filled accent pin, crossed accent pin.
  Widget _buildPinFilterButton(PeadraColors colors) {
    final iconColor = _pinnedFilter == _PinnedFilter.all
        ? colors.textSecondary
        : colors.accent;
    final label = switch (_pinnedFilter) {
      _PinnedFilter.all => 'pin_filter_all',
      _PinnedFilter.only => 'pin_filter_only',
      _PinnedFilter.except => 'pin_filter_except',
    };
    return Tooltip(
      message: Translator.t(label),
      child: OutlinedButton(
        onPressed: _cyclePinnedFilter,
        style: OutlinedButton.styleFrom(
          backgroundColor: colors.surface,
          foregroundColor: iconColor,
          minimumSize: const Size(0, 56),
          padding: EdgeInsets.zero,
          side: BorderSide(
            color: _pinnedFilter == _PinnedFilter.all
                ? colors.placeholderColor.withValues(alpha: 0.4)
                : colors.accent,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        child: switch (_pinnedFilter) {
          _PinnedFilter.all => Icon(Icons.push_pin_outlined, color: iconColor),
          _PinnedFilter.only => Icon(Icons.push_pin, color: iconColor),
          _PinnedFilter.except => _pinOffIcon(iconColor),
        },
      ),
    );
  }

  Widget _pinOffIcon(Color color) => SizedBox(
    width: 22,
    height: 22,
    child: Stack(
      alignment: Alignment.center,
      children: [
        Icon(Icons.push_pin_outlined, color: color, size: 20),
        Transform.rotate(
          angle: -pi / 4,
          child: Container(
            width: 22,
            height: 2,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(1),
            ),
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final themeName = context.watch<ThemeProvider>().themeName;
    final colors = PeadraTheme.getColors(themeName);
    final currency = context.watch<SettingsProvider>().currency;
    final isPhone = ResponsiveLayout.isPhone(context);

    return Padding(
      padding: ResponsiveLayout.pagePaddingAll(context).copyWith(bottom: 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      Translator.t('trans_title'),
                      style: TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.bold,
                        color: colors.text,
                      ),
                    ),
                  ],
                ),
              ),
              FloatingActionButton(
                onPressed: () => _showTransactionModal(),
                backgroundColor: colors.accent,
                child: const Icon(Icons.add, color: Colors.white),
              ),
              const SizedBox(width: 12),
              IconButton(
                icon: Icon(Icons.repeat, color: colors.accent),
                tooltip: Translator.t('rec_title'),
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const RecurringView()),
                  );
                },
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                flex: isPhone ? 4 : 1,
                child: TextField(
                  controller: _searchController,
                  // Flutter only auto-unfocuses on tap-outside on desktop;
                  // mobile keeps the field (and keyboard) alive, so match the
                  // desktop behavior explicitly.
                  onTapOutside: (_) =>
                      FocusManager.instance.primaryFocus?.unfocus(),
                  onChanged: (v) {
                    _searchQuery = v;
                    _searchDebounce?.cancel();
                    _searchDebounce = Timer(
                      const Duration(milliseconds: 300),
                      () {
                        _loadTransactions();
                      },
                    );
                  },
                  decoration: InputDecoration(
                    hintText: Translator.t('trans_search_placeholder'),
                    prefixIcon: Icon(
                      Icons.search,
                      color: colors.placeholderColor,
                    ),
                    suffixIcon: ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _searchController,
                      builder: (_, value, _) => value.text.isEmpty
                          ? const SizedBox.shrink()
                          : IconButton(
                              icon: Icon(
                                Icons.close,
                                color: colors.placeholderColor,
                                size: 20,
                              ),
                              tooltip: Translator.t('btn_clear_search'),
                              onPressed: _clearSearch,
                            ),
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    filled: true,
                    fillColor: colors.surface,
                  ),
                ),
              ),
              if (isPhone)
                Expanded(
                  flex: 1,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: _buildPinFilterButton(colors),
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: SizedBox(
                    width: 56,
                    child: _buildPinFilterButton(colors),
                  ),
                ),
            ],
          ),
          if (_tags.isNotEmpty) ...[const SizedBox(height: 8), _buildTagBar()],
          if (_accounts.isNotEmpty) ...[
            const SizedBox(height: 8),
            _buildAccountBar(),
          ],
          const SizedBox(height: 16),
          Expanded(
            child: _loading
                ? Center(child: CircularProgressIndicator(color: colors.accent))
                : _displayItems.isEmpty
                ? Center(
                    child: Text(
                      Translator.t('trans_no_recent'),
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 16,
                      ),
                    ),
                  )
                : RefreshIndicator(
                    onRefresh: () => _loadTransactions(),
                    child: _buildTransactionList(colors, currency),
                  ),
          ),
        ],
      ),
    );
  }

  /// Shared horizontal filter-chip bar for tags and accounts.
  Widget _buildChipBar({
    required List<({String id, String name})> items,
    required Map<String, Color> colors,
    required Set<String> selected,
    required ScrollController controller,
  }) {
    return SizedBox(
      height: 40,
      child: Listener(
        onPointerSignal: (event) {
          if (event is PointerScrollEvent && controller.hasClients) {
            controller.jumpTo(
              (controller.offset + event.scrollDelta.dy).clamp(
                0.0,
                controller.position.maxScrollExtent,
              ),
            );
          }
        },
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          controller: controller,
          itemCount: items.length,
          separatorBuilder: (_, _) => const SizedBox(width: 6),
          itemBuilder: (context, index) {
            final item = items[index];
            final isSelected = selected.contains(item.id);
            final color = colors[item.id] ?? const Color(0xFF1976D2);
            return FilterChip(
              label: Text(item.name),
              labelStyle: TextStyle(
                color: isSelected ? Colors.white : color,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
              selected: isSelected,
              selectedColor: color,
              backgroundColor: color.withValues(alpha: 0.1),
              checkmarkColor: Colors.white,
              side: BorderSide(
                color: isSelected ? color : color.withValues(alpha: 0.3),
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 4),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
              onSelected: (selectedNow) {
                setState(() {
                  if (selectedNow) {
                    selected.add(item.id);
                  } else {
                    selected.remove(item.id);
                  }
                });
                _loadTransactions();
              },
            );
          },
        ),
      ),
    );
  }

  /// Memoized tag filter bar: chip colors come from [_tagColors] (parsed
  /// once when the tag list loads), so builds do no parsing.
  Widget _buildTagBar() => _buildChipBar(
    items: [
      for (final tag in _tags)
        if (tag.id != null) (id: tag.id!, name: tag.name),
    ],
    colors: _tagColors,
    selected: _selectedTagIds,
    controller: _tagScrollController,
  );

  /// Memoized account filter bar: chip colors come from [_accountColors].
  Widget _buildAccountBar() => _buildChipBar(
    items: [
      for (final acct in _accounts)
        if (acct.id != null) (id: acct.id!, name: acct.name),
    ],
    colors: _accountColors,
    selected: _selectedAccountIds,
    controller: _accountScrollController,
  );

  Widget _buildTransactionList(PeadraColors colors, String defaultCurrency) {
    final upcomingItems = _upcoming;
    final currentItems = _current;
    final hasUpcoming = upcomingItems.isNotEmpty;
    final toggleCount = hasUpcoming ? 1 : 0;
    final visibleUpcoming = hasUpcoming && _showUpcoming
        ? upcomingItems.length
        : 0;
    final isPhone = ResponsiveLayout.isPhone(context);

    return ListView.builder(
      itemCount:
          toggleCount +
          visibleUpcoming +
          currentItems.length +
          (_hasMore ? 1 : 0),
      itemBuilder: (context, index) {
        if (index == 0 && hasUpcoming) {
          return _buildUpcomingToggle(colors, upcomingItems.length, isPhone);
        }
        var itemIndex = index - toggleCount;
        if (itemIndex < visibleUpcoming) {
          return _buildTransactionTile(
            upcomingItems[itemIndex],
            colors,
            defaultCurrency,
            upcoming: true,
            viewIndex: index,
          );
        }
        itemIndex -= visibleUpcoming;
        if (itemIndex < currentItems.length) {
          return _buildTransactionTile(
            currentItems[itemIndex],
            colors,
            defaultCurrency,
            viewIndex: index,
          );
        }
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              TextButton(
                onPressed: () => _loadTransactions(loadMore: true),
                child: Text(Translator.t('btn_load_more')),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: () => _loadTransactions(loadAll: true),
                child: Text(Translator.t('btn_load_all')),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildUpcomingToggle(PeadraColors colors, int count, bool isPhone) {
    final toggle = Card(
      color: colors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      margin: isPhone ? null : EdgeInsets.zero,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => setState(() => _showUpcoming = !_showUpcoming),
        child: ListTile(
          leading: Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: colors.info.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(Icons.schedule, color: colors.info, size: 20),
          ),
          title: Text(
            Translator.t('trans_upcoming'),
            style: TextStyle(color: colors.text, fontWeight: FontWeight.w600),
          ),
          subtitle: Text(
            Translator.t('trans_upcoming_count', params: {'count': '$count'}),
            style: TextStyle(color: colors.textSecondary, fontSize: 12),
          ),
          trailing: Icon(
            _showUpcoming ? Icons.expand_less : Icons.expand_more,
            color: colors.placeholderColor,
          ),
        ),
      ),
    );

    return isPhone
        ? toggle
        : Padding(padding: const EdgeInsets.only(bottom: 8), child: toggle);
  }

  /// True when the work-hours caption should appear under this transaction's
  /// amount (expense/income only, option enabled, hourly rate set).
  bool _workHoursApplies(TransactionWithDetails txn) {
    final s = context.read<SettingsProvider>();
    return s.showWorkHours &&
        s.hourlyRate > 0 &&
        txn.transactionType != 'transfer';
  }

  String _workHoursText(double amount) {
    final hours = amount.abs() / context.read<SettingsProvider>().hourlyRate;
    final s = hours.toStringAsFixed(1);
    return '≈ ${s.endsWith('.0') ? s.substring(0, s.length - 2) : s} h';
  }

  Widget _buildTransactionTile(
    _DisplayItem item,
    PeadraColors colors,
    String defaultCurrency, {
    bool upcoming = false,
    int viewIndex = 0,
  }) {
    if (item.isMergedTransfer) {
      return _buildMergedTransferTile(
        item,
        colors,
        defaultCurrency,
        upcoming: upcoming,
        viewIndex: viewIndex,
      );
    }

    final txn = item.transaction!;
    final isIncome = txn.transactionType == 'income';
    final isTransfer = txn.transactionType == 'transfer';
    final bgColor = isIncome
        ? colors.incomeBg
        : isTransfer
        ? colors.transferBg
        : colors.expenseBg;
    final iconColor = isIncome
        ? colors.incomeIcon
        : isTransfer
        ? colors.transferIcon
        : colors.expenseIcon;
    final icon = isIncome
        ? Icons.arrow_outward
        : isTransfer
        ? Icons.swap_horiz
        : Icons.south_east;
    final sign = isIncome
        ? '+'
        : isTransfer
        ? ''
        : '-';

    final displayCurrency =
        (txn.accountCurrency != null && txn.accountCurrency!.isNotEmpty)
        ? txn.accountCurrency!
        : (txn.currency.isNotEmpty ? txn.currency : defaultCurrency);
    final isPhone = ResponsiveLayout.isPhone(context);
    // Orphaned transfer halves (counterpart account deleted, or counterpart
    // transaction deleted) still show a meaningful "Transfer from A to B"
    // title instead of a raw stale description. Non-transfer transactions
    // fall through to their description via the fallback.
    final singleEnds = transferEndsForSingle(
      ownAccountName: txn.accountName,
      text: _legText(txn),
    );
    final singleTitle = transferTitle(
      source: singleEnds.source,
      dest: singleEnds.dest,
      template: Translator.t('trans_transfer_from_to'),
      fallback: txn.descriptionName ?? '-',
    );
    final tagColor = txn.tagColor == null
        ? const Color(0xFF1976D2)
        : Color(int.parse(txn.tagColor!.replaceFirst('#', '0xFF')));

    final card = Card(
      color: upcoming ? _upcomingBackground(colors) : colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: txn.pinned
            ? BorderSide(color: colors.accent, width: 2.5)
            : BorderSide.none,
      ),
      margin: EdgeInsets.zero,
      child: ListTile(
        leading: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(icon, color: iconColor, size: 20),
        ),
        title: Row(
          children: [
            if (txn.recurringId != null) ...[
              Icon(Icons.repeat, color: colors.placeholderColor, size: 14),
              const SizedBox(width: 4),
            ],
            Expanded(
              child: Text(
                singleTitle,
                style: TextStyle(
                  color: colors.text,
                  fontWeight: FontWeight.w500,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        subtitle: Row(
          children: [
            Expanded(
              child: Text(
                '${Translator.formatDate(txn.date, compact: isPhone)}${txn.accountName != null ? " · ${txn.accountName}" : ""}',
                style: TextStyle(color: colors.textSecondary, fontSize: 12),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (isPhone && txn.tagName != null) ...[
              const SizedBox(width: 6),
              TagChip(
                label: txn.tagName!,
                color: tagColor,
                surface: colors.surface,
                fontSize: 10,
                fontWeight: FontWeight.w500,
              ),
            ],
          ],
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!isPhone && txn.recurringId != null) ...[
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 3,
                ),
                decoration: BoxDecoration(
                  color: colors.accent.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  _recurringFrequencyLabel(txn.recurringFrequency),
                  style: TextStyle(
                    color: colors.accent,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
            ],
            if (!isPhone && txn.tagName != null) ...[
              TagChip(
                label: txn.tagName!,
                color: tagColor,
                surface: colors.surface,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 3,
                ),
                borderRadius: BorderRadius.circular(6),
              ),
              const SizedBox(width: 8),
            ],
            _amountColumn(
              txn,
              colors,
              displayCurrency,
              isIncome,
              isTransfer,
              sign,
            ),
          ],
        ),
        onTap: () => _showTransactionPreview(txn),
      ),
    );

    // Keyed by the appear epoch: bumping it (view re-entered) recreates the
    // wrapper state so the staggered blur entrance replays, while plain
    // refreshes — same epoch — keep the settled rows untouched.
    return AppearAnimation(
      key: ValueKey('appear:${txn.id}:$_appearEpoch'),
      index: viewIndex,
      child: Padding(padding: const EdgeInsets.only(bottom: 8), child: card),
    );
  }

  /// The trailing amount of a tile, with the work-hours equivalent stacked
  /// below it when enabled (regular income/expense only — transfers don't
  /// move money in or out of the budget).
  Widget _amountColumn(
    TransactionWithDetails txn,
    PeadraColors colors,
    String displayCurrency,
    bool isIncome,
    bool isTransfer,
    String sign,
  ) {
    final texts = [
      Text(
        '$sign${CurrencyService.formatAmount(txn.amount, displayCurrency)}',
        style: TextStyle(
          color: isIncome
              ? colors.success
              : isTransfer
              ? colors.transferColor
              : colors.error,
          fontWeight: FontWeight.w600,
          fontSize: 14,
        ),
      ),
    ];
    if (!isTransfer && _workHoursApplies(txn)) {
      texts.add(
        Text(
          _workHoursText(txn.amount.toDouble()),
          style: TextStyle(color: colors.textSecondary, fontSize: 11),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: texts,
    );
  }

  Widget _buildMergedTransferTile(
    _DisplayItem item,
    PeadraColors colors,
    String defaultCurrency, {
    bool upcoming = false,
    int viewIndex = 0,
  }) {
    final txn = item.transaction!;
    final pairedTxn = item.pairedTransaction;
    final srcCurrency =
        (txn.accountCurrency != null && txn.accountCurrency!.isNotEmpty)
        ? txn.accountCurrency!
        : (txn.currency.isNotEmpty ? txn.currency : defaultCurrency);
    final destCurrency =
        (pairedTxn != null &&
            pairedTxn.accountCurrency != null &&
            pairedTxn.accountCurrency!.isNotEmpty)
        ? pairedTxn.accountCurrency!
        : (pairedTxn != null && pairedTxn.currency.isNotEmpty
              ? pairedTxn.currency
              : defaultCurrency);
    // sourceName/destName already fall back to names parsed from the legs'
    // description texts (see _mergeTransfers), so deleted accounts still
    // show their historical names instead of '?'. The raw description is the
    // last resort when neither end is known.
    final transferTitleText = transferTitle(
      source: item.sourceName,
      dest: item.destName,
      template: Translator.t('trans_transfer_from_to'),
      fallback: txn.descriptionName ?? '-',
    );

    final isSameCurrency = srcCurrency == destCurrency;
    final amountText = isSameCurrency
        ? CurrencyService.formatAmount(txn.amount, srcCurrency)
        : '${CurrencyService.formatAmount(txn.amount, srcCurrency)} → ${CurrencyService.formatAmount(pairedTxn?.amount ?? txn.amount, destCurrency)}';

    final card = Card(
      color: upcoming ? _upcomingBackground(colors) : colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: txn.pinned
            ? BorderSide(color: colors.accent, width: 1.5)
            : BorderSide.none,
      ),
      margin: EdgeInsets.zero,
      child: ListTile(
        leading: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: colors.transferBg,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(Icons.swap_horiz, color: colors.transferIcon, size: 20),
        ),
        title: Text(
          transferTitleText,
          style: TextStyle(color: colors.text, fontWeight: FontWeight.w500),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          Translator.formatDate(
            txn.date,
            compact: ResponsiveLayout.isPhone(context),
          ),
          style: TextStyle(color: colors.textSecondary, fontSize: 12),
        ),
        trailing: Text(
          amountText,
          style: TextStyle(
            color: colors.transferColor,
            fontWeight: FontWeight.w600,
            fontSize: isSameCurrency ? 14 : 12,
          ),
        ),
        onTap: () => _showTransactionPreview(txn, pairedTxn: pairedTxn),
      ),
    );

    return AppearAnimation(
      key: ValueKey('appear:${txn.id}:$_appearEpoch'),
      index: viewIndex,
      child: Padding(padding: const EdgeInsets.only(bottom: 8), child: card),
    );
  }
}
