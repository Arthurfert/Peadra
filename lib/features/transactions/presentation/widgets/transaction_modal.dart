import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:decimal/decimal.dart';
import 'package:provider/provider.dart';

import '../../../../core/i18n/translator.dart';
import '../../../../core/providers/theme_provider.dart';
import '../../../../core/database/database_manager.dart';
import '../../../../core/models/account.dart';
import '../../../../core/models/tag.dart';
import '../../../../core/models/transaction.dart';
import '../../../../core/models/recurring_transaction.dart';
import '../../../../core/theme/peadra_colors.dart';
import '../../../../core/services/currency_service.dart';
import '../../../../core/responsive/responsive_layout.dart';
import '../../../../shared/widgets/peadra_modal.dart';

typedef OnTransactionSaved = void Function(Map<String, dynamic> data);

class TransactionModal extends StatefulWidget {
  final List<Account> accounts;

  /// Accounts selectable as transfer endpoints. Includes the Stock Market
  /// account while [accounts] keeps normal transaction creation stock-free.
  final List<Account>? transferAccounts;
  final OnTransactionSaved onSave;
  final String transactionType;
  final TransactionWithDetails? editTransaction;
  final TransactionWithDetails? editPairedTransaction;
  final RecurringTransactionWithDetails? editRecurring;
  final bool defaultRecurring;

  const TransactionModal({
    super.key,
    required this.accounts,
    this.transferAccounts,
    required this.onSave,
    this.transactionType = 'expense',
    this.editTransaction,
    this.editPairedTransaction,
    this.editRecurring,
    this.defaultRecurring = false,
  });

  @override
  State<TransactionModal> createState() => _TransactionModalState();
}

class _TransactionModalState extends State<TransactionModal> {
  final _db = DatabaseManager.instance;

  List<Account> get _transferAccounts =>
      widget.transferAccounts ?? widget.accounts;
  final _dateController = TextEditingController(
    text: DateTime.now().toIso8601String().substring(0, 10),
  );
  final _descController = TextEditingController();
  final _amountController = TextEditingController();
  final _notesController = TextEditingController();
  final _endDateController = TextEditingController();

  String _transactionType = 'expense';
  String? _selectedAccountId;
  String? _sourceAccountId;
  String? _destAccountId;
  String _selectedCurrency = 'EUR';
  bool _isRecurring = false;
  String _frequency = 'monthly';
  int _interval = 1;
  int _dayOfWeek = DateTime.now().weekday;
  int _dayOfMonth = DateTime.now().day;
  bool _hasEndDate = false;
  List<String> _suggestions = [];
  bool _showSuggestions = false;
  double? _exchangeRate;
  Decimal? _convertedAmount;
  List<Tag> _tags = [];
  String? _selectedTagId;

  /// Tag automatically applied from the typed description, if any.
  String? _autoTaggedId;

  /// True once the user picked a tag (or "None") themselves; disables
  /// further automatic tag filing for this session.
  bool _tagTouched = false;
  Timer? _suggestionDebounce;

  bool get _isTransfer => _transactionType == 'transfer';

  bool get _showRecurringSection =>
      widget.editRecurring != null ||
      (widget.editTransaction == null && !_isTransfer);

  @override
  void initState() {
    super.initState();
    _transactionType = widget.editPairedTransaction != null
        ? 'transfer'
        : widget.editTransaction?.transactionType ??
              widget.editRecurring?.transactionType ??
              widget.transactionType;
    _isRecurring = widget.editRecurring != null || widget.defaultRecurring;

    if (widget.editRecurring != null) {
      final rec = widget.editRecurring!;
      _dateController.text = rec.startDate;
      _descController.text = rec.descriptionName ?? '';
      _amountController.text = rec.amount.toString();
      _notesController.text = rec.notes ?? '';
      _selectedAccountId = rec.accountId;
      _selectedCurrency = rec.currency.isNotEmpty ? rec.currency : 'EUR';
      _frequency = rec.frequency;
      _interval = rec.interval;
      _dayOfWeek = rec.dayOfWeek ?? DateTime.now().weekday;
      _dayOfMonth = rec.dayOfMonth ?? DateTime.now().day;
      _hasEndDate = rec.endDate != null;
      _endDateController.text = rec.endDate ?? '';
      _selectedTagId = rec.tagId;
    } else if (widget.editTransaction != null) {
      final tx = widget.editTransaction!;
      _dateController.text = tx.date;
      _descController.text = tx.descriptionName ?? '';
      _amountController.text = tx.amount.toString();
      _notesController.text = tx.notes ?? '';
      _selectedAccountId = tx.accountId;
      _selectedCurrency = tx.currency.isNotEmpty ? tx.currency : 'EUR';
      // Tags are not allowed on transfers
      _selectedTagId = _transactionType == 'transfer' ? null : tx.tagId;
      if (_transactionType == 'transfer') {
        _sourceAccountId = tx.accountId;
        final paired = widget.editPairedTransaction;
        if (paired != null) {
          _destAccountId = paired.accountId;
        }
      }
    }

    if (widget.accounts.isNotEmpty) {
      final defaultAccount = widget.accounts.firstWhere(
        (a) => a.isDefault,
        orElse: () => widget.accounts.first,
      );
      _selectedAccountId ??= defaultAccount.id;
      final transferAccounts = _transferAccounts;
      if (transferAccounts.isNotEmpty) {
        _sourceAccountId ??= transferAccounts.first.id;
        _destAccountId ??= transferAccounts.length > 1
            ? transferAccounts[1].id
            : transferAccounts.first.id;
      }
      if (widget.editTransaction == null && widget.editRecurring == null) {
        _selectedCurrency = defaultAccount.currency;
      }
    }

    _amountController.addListener(_onAmountChanged);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadTags();
      _updateExchangeRate();
    });
  }

  Future<void> _loadTags() async {
    final tags = await _db.getAllTags();
    if (mounted) {
      setState(() {
        _tags = tags;
      });
    }
  }

  @override
  void dispose() {
    _suggestionDebounce?.cancel();
    _dateController.dispose();
    _descController.dispose();
    _amountController.dispose();
    _notesController.dispose();
    _endDateController.dispose();
    super.dispose();
  }

  void _onAmountChanged() {
    _updateConvertedAmount();
  }

  Future<void> _updateExchangeRate() async {
    if (_transactionType != 'transfer' ||
        _sourceAccountId == null ||
        _destAccountId == null) {
      if (mounted) {
        setState(() {
          _exchangeRate = null;
          _convertedAmount = null;
        });
      }
      return;
    }

    final srcCurrency = _getSourceCurrency();
    final destCurrency = _getDestCurrency();

    if (srcCurrency == destCurrency) {
      if (mounted) {
        setState(() {
          _exchangeRate = null;
          _convertedAmount = null;
        });
      }
      return;
    }

    final rate = await _db.getExchangeRate(srcCurrency, destCurrency);
    if (!mounted) return;
    // Single setState for rate + converted amount (was two).
    setState(() {
      _exchangeRate = rate;
      _convertedAmount = _computeConvertedAmount(rate);
    });
  }

  Decimal? _computeConvertedAmount(double? rate) {
    if (rate == null) return null;
    final amount = Decimal.tryParse(_amountController.text);
    if (amount != null && amount > Decimal.zero) {
      return amount * Decimal.parse(rate.toString());
    }
    return null;
  }

  void _updateConvertedAmount() {
    setState(() {
      _convertedAmount = _computeConvertedAmount(_exchangeRate);
    });
  }

  String _getSourceCurrency() {
    if (_sourceAccountId == null) return 'EUR';
    final acct = widget.accounts.firstWhere(
      (a) => a.id == _sourceAccountId,
      orElse: () => widget.accounts.first,
    );
    return acct.currency.isNotEmpty ? acct.currency : 'EUR';
  }

  String _getDestCurrency() {
    if (_destAccountId == null) return 'EUR';
    final acct = widget.accounts.firstWhere(
      (a) => a.id == _destAccountId,
      orElse: () => widget.accounts.first,
    );
    return acct.currency.isNotEmpty ? acct.currency : 'EUR';
  }

  void _onDescriptionChanged(String value) {
    _suggestionDebounce?.cancel();
    if (value.trim().isEmpty) {
      setState(() {
        _suggestions = [];
        _showSuggestions = false;
      });
      _clearAutoTagIfUntouched();
      return;
    }
    _suggestionDebounce = Timer(const Duration(milliseconds: 300), () async {
      final query = value.trim();
      if (query.isEmpty) return;
      final results = await _db.searchDescriptions(query, limit: 20);
      if (!mounted) return;
      setState(() {
        _suggestions = results;
        _showSuggestions = results.isNotEmpty;
      });
      await _applyAutoTag(query);
    });
  }

  void _selectSuggestion(String suggestion) {
    _suggestionDebounce?.cancel();
    _descController.text = suggestion;
    setState(() {
      _showSuggestions = false;
      _suggestions = [];
    });
    _applyAutoTag(suggestion);
  }

  /// Pre-fills the tag historically associated with [description] (most used,
  /// ties broken deterministically) unless the user already picked one.
  Future<void> _applyAutoTag(String description) async {
    if (_isTransfer || _tagTouched) return;
    final name = description.trim();
    if (name.isEmpty) return;
    final tag = await _db.getTagForDescription(name);
    if (!mounted) return;
    // Never override a tag that came from the edited transaction or from an
    // explicit user choice; only fill an empty slot or replace a previous
    // automatic pick.
    if (_selectedTagId != null && _selectedTagId != _autoTaggedId) return;
    final tagId = tag?.id;
    final resolved = tagId != null && _tags.any((t) => t.id == tagId)
        ? tagId
        : null;
    if (resolved == _selectedTagId) return;
    setState(() {
      _selectedTagId = resolved;
      _autoTaggedId = resolved;
    });
  }

  void _clearAutoTagIfUntouched() {
    if (_tagTouched || _autoTaggedId == null) return;
    if (_selectedTagId != _autoTaggedId) return;
    setState(() {
      _selectedTagId = null;
      _autoTaggedId = null;
    });
  }

  void _pickDate(TextEditingController controller) async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime.tryParse(controller.text) ?? now,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked != null) {
      setState(() {
        controller.text = picked.toIso8601String().substring(0, 10);
        if (controller == _dateController) {
          _dayOfWeek = picked.weekday;
          _dayOfMonth = picked.day;
        }
      });
    }
  }

  bool _validate() {
    if (_transactionType != 'transfer' && _descController.text.trim().isEmpty) {
      return false;
    }
    final amount = Decimal.tryParse(_amountController.text);
    if (amount == null || amount <= Decimal.zero) return false;
    if (_transactionType == 'transfer' && _sourceAccountId == _destAccountId) {
      return false;
    }
    if (_showRecurringSection && _isRecurring) {
      if (_hasEndDate) {
        final end = _endDateController.text.trim();
        if (end.isEmpty) return false;
        if (end.compareTo(_dateController.text.trim()) < 0) return false;
      }
    }
    return true;
  }

  void _save() {
    if (!_validate()) return;

    final amount = Decimal.tryParse(_amountController.text) ?? Decimal.zero;
    final data = <String, dynamic>{
      'date': _dateController.text,
      'description': _descController.text.trim(),
      'amount': amount,
      'transaction_type': _transactionType,
      'notes': _notesController.text.trim().isNotEmpty
          ? _notesController.text.trim()
          : null,
      'currency': _selectedCurrency,
      'tag_id': _selectedTagId,
      'is_recurring': _showRecurringSection && _isRecurring,
    };

    if (_showRecurringSection && _isRecurring) {
      data['frequency'] = _frequency;
      data['interval'] = _interval;
      data['day_of_week'] = _frequency == 'weekly' ? _dayOfWeek : null;
      data['day_of_month'] = (_frequency == 'monthly' || _frequency == 'yearly')
          ? _dayOfMonth
          : null;
      data['start_date'] = _dateController.text.trim();
      data['end_date'] = _hasEndDate ? _endDateController.text.trim() : null;
    }

    if (_transactionType == 'transfer') {
      data['source_id'] = _sourceAccountId;
      data['dest_id'] = _destAccountId;
      final srcName = _transferAccounts
          .firstWhere(
            (a) => a.id == _sourceAccountId,
            orElse: () => _transferAccounts.first,
          )
          .name;
      final destName = _transferAccounts
          .firstWhere(
            (a) => a.id == _destAccountId,
            orElse: () => _transferAccounts.first,
          )
          .name;
      data['source_name'] = srcName;
      data['dest_name'] = destName;
      data['description'] = Translator.t('trans_transfer');
    } else {
      data['category_id'] = _selectedAccountId;
    }

    widget.onSave(data);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final themeName = context.watch<ThemeProvider>().themeName;
    final colors = PeadraTheme.getColors(themeName);
    final isPhone = ResponsiveLayout.isPhone(context);

    final typeLabels = {
      'income': Translator.t('modal_new_income'),
      'expense': Translator.t('modal_new_expense'),
      'transfer': Translator.t('modal_new_transfer'),
    };
    final canSave = _validate();
    final title = widget.editRecurring != null
        ? Translator.t('rec_edit')
        : widget.editTransaction != null
        ? Translator.t('modal_edit_transaction')
        : typeLabels[_transactionType] ?? Translator.t('modal_new_transaction');

    final saveAction = ElevatedButton(
      onPressed: canSave ? _save : null,
      style: ElevatedButton.styleFrom(
        backgroundColor: colors.accent,
        disabledBackgroundColor: colors.placeholderColor.withValues(alpha: 0.3),
      ),
      child: Text(
        Translator.t('btn_save'),
        style: const TextStyle(color: Colors.white),
      ),
    );

    final form = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // Type selector
        _buildTypeSelector(
          colors,
          enabled:
              widget.editPairedTransaction == null &&
              (widget.editTransaction == null ||
                  widget.editTransaction!.transactionType != 'transfer'),
        ),
        const SizedBox(height: 16),

        // Date
        _buildDateField(colors),
        const SizedBox(height: 12),

        // Description (not for transfers). Scoped rebuild: typing only
        // rebuilds this subtree, not the whole modal.
        if (_transactionType != 'transfer') ...[
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _descController,
            builder: (_, _, _) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildDescriptionField(colors),
                if (_showSuggestions) _buildSuggestions(colors),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],

        // Amount
        _buildAmountField(colors),
        const SizedBox(height: 12),

        // Account selection
        if (_transactionType == 'transfer') ...[
          _buildTransferAccounts(colors),
        ] else ...[
          _buildAccountDropdown(colors),
        ],
        const SizedBox(height: 12),

        // Tag selection (not for transfers)
        if (_transactionType != 'transfer') ...[
          _buildTagSelector(colors),
          const SizedBox(height: 12),
        ],

        // Recurring section
        if (_showRecurringSection) ...[
          _buildRecurringSection(colors),
          const SizedBox(height: 12),
        ],

        // Notes
        _buildNotesField(colors),
      ],
    );

    if (isPhone) {
      // App-standard bottom sheet (matches every other modal). The type
      // selector doubles as the header, so the repeating title is dropped.
      return PeadraModal(content: form, actions: [saveAction]);
    }

    return AlertDialog(
      backgroundColor: colors.surface,
      title: Text(
        title,
        style: TextStyle(fontWeight: FontWeight.bold, color: colors.text),
      ),
      content: SizedBox(width: 480, child: SingleChildScrollView(child: form)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(Translator.t('btn_cancel')),
        ),
        saveAction,
      ],
    );
  }

  Widget _buildTypeSelector(PeadraColors colors, {bool enabled = true}) {
    final transferEnabled = enabled && widget.editRecurring == null;
    return Row(
      children: [
        _buildTypeChip(
          'expense',
          Translator.t('trans_expense'),
          colors.expenseIcon,
          colors,
          enabled: enabled,
        ),
        const SizedBox(width: 8),
        _buildTypeChip(
          'income',
          Translator.t('trans_income'),
          colors.incomeIcon,
          colors,
          enabled: enabled,
        ),
        const SizedBox(width: 8),
        _buildTypeChip(
          'transfer',
          Translator.t('trans_transfer'),
          colors.transferIcon,
          colors,
          enabled: transferEnabled,
        ),
      ],
    );
  }

  Widget _buildTypeChip(
    String type,
    String label,
    Color color,
    PeadraColors colors, {
    bool enabled = true,
  }) {
    final isSelected = _transactionType == type;
    return Expanded(
      child: GestureDetector(
        onTap: enabled
            ? () => setState(() {
                _transactionType = type;
                if (type == 'transfer') {
                  _isRecurring = false;
                }
              })
            : null,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(
            color: isSelected ? color.withValues(alpha: 0.15) : colors.bg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: isSelected ? color : colors.borderColor,
              width: isSelected ? 2 : 1,
            ),
          ),
          child: Center(
            child: Text(
              label,
              style: TextStyle(
                color: enabled
                    ? (isSelected ? color : colors.textSecondary)
                    : colors.placeholderColor,
                fontWeight: isSelected ? FontWeight.w600 : FontWeight.normal,
                fontSize: 13,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDateField(PeadraColors colors) {
    return TextField(
      controller: _dateController,
      readOnly: true,
      onTap: () => _pickDate(_dateController),
      decoration: InputDecoration(
        labelText: Translator.t('trans_date'),
        suffixIcon: Icon(Icons.calendar_today, color: colors.placeholderColor),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        filled: true,
        fillColor: colors.bg,
      ),
    );
  }

  Widget _buildDescriptionField(PeadraColors colors) {
    final hint = _transactionType == 'income'
        ? Translator.t('hint_income')
        : Translator.t('hint_expense');

    return TextField(
      controller: _descController,
      onChanged: _onDescriptionChanged,
      maxLength: 500,
      decoration: InputDecoration(
        labelText: Translator.t('trans_description'),
        hintText: hint,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        filled: true,
        fillColor: colors.bg,
      ),
    );
  }

  Widget _buildSuggestions(PeadraColors colors) {
    return Container(
      constraints: const BoxConstraints(maxHeight: 150),
      margin: const EdgeInsets.only(top: 4),
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.borderColor),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Material(
        color: Colors.transparent,
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: _suggestions.length,
          itemBuilder: (context, index) {
            final s = _suggestions[index];
            return ListTile(
              dense: true,
              title: Text(
                s,
                style: TextStyle(color: colors.text, fontSize: 14),
              ),
              onTap: () => _selectSuggestion(s),
            );
          },
        ),
      ),
    );
  }

  Widget _buildAmountField(PeadraColors colors) {
    return TextField(
      controller: _amountController,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      inputFormatters: const [_CommaToDotFormatter()],
      maxLength: 20,
      decoration: InputDecoration(
        labelText:
            '${Translator.t('trans_amount')} (${CurrencyService.getSymbol(_selectedCurrency)})',
        hintText: Translator.t('hint_amount'),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        filled: true,
        fillColor: colors.bg,
      ),
    );
  }

  Widget _buildAccountDropdown(PeadraColors colors) {
    return DropdownButtonFormField<String>(
      initialValue: _selectedAccountId,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: Translator.t('trans_account'),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        filled: true,
        fillColor: colors.bg,
      ),
      items: widget.accounts
          .map((a) => DropdownMenuItem(value: a.id, child: Text(a.name)))
          .toList(),
      onChanged: (v) {
        setState(() => _selectedAccountId = v);
        if (v != null) {
          final acct = widget.accounts.firstWhere((a) => a.id == v);
          setState(() => _selectedCurrency = acct.currency);
        }
      },
    );
  }

  Widget _buildTransferAccounts(PeadraColors colors) {
    return Column(
      children: [
        DropdownButtonFormField<String>(
          initialValue: _sourceAccountId,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: Translator.t('trans_account_from'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            filled: true,
            fillColor: colors.bg,
          ),
          items: _transferAccounts
              .map((a) => DropdownMenuItem(value: a.id, child: Text(a.name)))
              .toList(),
          onChanged: (v) {
            setState(() => _sourceAccountId = v);
            if (v != null) {
              final acct = _transferAccounts.firstWhere(
                (a) => a.id == v,
                orElse: () => _transferAccounts.first,
              );
              setState(() => _selectedCurrency = acct.currency);
            }
            _updateExchangeRate();
          },
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<String>(
          initialValue: _destAccountId,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: Translator.t('trans_account_to'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            filled: true,
            fillColor: colors.bg,
          ),
          items: _transferAccounts
              .map((a) => DropdownMenuItem(value: a.id, child: Text(a.name)))
              .toList(),
          onChanged: (v) {
            setState(() => _destAccountId = v);
            _updateExchangeRate();
          },
        ),
        if (_exchangeRate != null && _convertedAmount != null) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: colors.accent.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: colors.accent.withValues(alpha: 0.3)),
            ),
            child: Row(
              children: [
                Icon(Icons.currency_exchange, color: colors.accent, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${Translator.t('modal_exchange_rate')}: 1 ${_getSourceCurrency()} = ${_exchangeRate!.toStringAsFixed(4)} ${_getDestCurrency()}',
                        style: TextStyle(
                          color: colors.text,
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${CurrencyService.formatAmount(Decimal.tryParse(_amountController.text) ?? Decimal.zero, _getSourceCurrency())} = ${CurrencyService.formatAmount(_convertedAmount!, _getDestCurrency())}',
                        style: TextStyle(
                          color: colors.accent,
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildTagSelector(PeadraColors colors) {
    return DropdownButtonFormField<String>(
      // Re-key so programmatic tag changes (auto-tag, new tag) are shown.
      key: ValueKey('tag:$_selectedTagId'),
      initialValue: _selectedTagId,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: Translator.t('trans_tag'),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        filled: true,
        fillColor: colors.bg,
        suffixIcon: IconButton(
          icon: Icon(Icons.add_circle_outline, color: colors.accent, size: 20),
          tooltip: Translator.t('tag_create'),
          onPressed: () => _showCreateTagDialog(colors),
        ),
      ),
      items: [
        DropdownMenuItem<String>(
          value: null,
          child: Text(
            Translator.t('tag_none'),
            style: TextStyle(color: colors.placeholderColor),
          ),
        ),
        ..._tags.map(
          (t) => DropdownMenuItem<String>(
            value: t.id,
            child: Row(
              children: [
                Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    color: Color(int.parse(t.color.replaceFirst('#', '0xFF'))),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Text(t.name),
              ],
            ),
          ),
        ),
      ],
      onChanged: (v) {
        setState(() {
          _selectedTagId = v;
          _tagTouched = true;
          _autoTaggedId = null;
        });
      },
    );
  }

  Widget _buildRecurringSection(PeadraColors colors) {
    // Editing a recurring template ignores is_recurring, so its switch stays off.
    final canEdit =
        widget.editTransaction == null && widget.editRecurring == null;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      decoration: BoxDecoration(
        color: colors.bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.borderColor),
      ),
      child: Column(
        children: [
          SwitchListTile(
            value: _isRecurring,
            onChanged: canEdit ? (v) => setState(() => _isRecurring = v) : null,
            dense: true,
            contentPadding: EdgeInsets.zero,
            activeTrackColor: colors.accent,
            title: Text(
              Translator.t('rec_enable'),
              style: TextStyle(
                color: canEdit ? colors.text : colors.placeholderColor,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          if (_isRecurring) ...[
            _buildFrequencyField(colors),
            const SizedBox(height: 12),
            if (_frequency == 'weekly') ...[
              _buildDayOfWeekField(colors),
              const SizedBox(height: 12),
            ],
            if (_frequency == 'monthly' || _frequency == 'yearly') ...[
              _buildDayOfMonthField(colors),
              const SizedBox(height: 12),
            ],
            _buildEndDateField(colors),
          ],
        ],
      ),
    );
  }

  Widget _buildFrequencyField(PeadraColors colors) {
    final frequencies = {
      'daily': Translator.t('rec_daily'),
      'weekly': Translator.t('rec_weekly'),
      'monthly': Translator.t('rec_monthly'),
      'yearly': Translator.t('rec_yearly'),
    };
    return Row(
      children: [
        Expanded(
          flex: 2,
          child: DropdownButtonFormField<String>(
            initialValue: _frequency,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: Translator.t('rec_frequency'),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              filled: true,
              fillColor: colors.surface,
            ),
            items: frequencies.entries
                .map(
                  (e) => DropdownMenuItem(value: e.key, child: Text(e.value)),
                )
                .toList(),
            onChanged: (v) {
              setState(() => _frequency = v ?? 'monthly');
            },
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: DropdownButtonFormField<int>(
            initialValue: _interval,
            decoration: InputDecoration(
              labelText: Translator.t('rec_interval'),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              filled: true,
              fillColor: colors.surface,
            ),
            items: List.generate(12, (i) => i + 1)
                .map((n) => DropdownMenuItem(value: n, child: Text('$n')))
                .toList(),
            onChanged: (v) => setState(() => _interval = v ?? 1),
          ),
        ),
      ],
    );
  }

  Widget _buildDayOfWeekField(PeadraColors colors) {
    final days = [
      (1, Translator.t('week_mon')),
      (2, Translator.t('week_tue')),
      (3, Translator.t('week_wed')),
      (4, Translator.t('week_thu')),
      (5, Translator.t('week_fri')),
      (6, Translator.t('week_sat')),
      (7, Translator.t('week_sun')),
    ];
    return DropdownButtonFormField<int>(
      initialValue: _dayOfWeek,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: Translator.t('rec_day_of_week'),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        filled: true,
        fillColor: colors.surface,
      ),
      items: days
          .map((d) => DropdownMenuItem(value: d.$1, child: Text(d.$2)))
          .toList(),
      onChanged: (v) =>
          setState(() => _dayOfWeek = v ?? DateTime.now().weekday),
    );
  }

  Widget _buildDayOfMonthField(PeadraColors colors) {
    return DropdownButtonFormField<int>(
      initialValue: _dayOfMonth,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: Translator.t('rec_day_of_month'),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        filled: true,
        fillColor: colors.surface,
      ),
      items: List.generate(
        31,
        (i) => i + 1,
      ).map((n) => DropdownMenuItem(value: n, child: Text('$n'))).toList(),
      onChanged: (v) => setState(() => _dayOfMonth = v ?? DateTime.now().day),
    );
  }

  Widget _buildEndDateField(PeadraColors colors) {
    return Column(
      children: [
        CheckboxListTile(
          value: _hasEndDate,
          onChanged: (v) => setState(() => _hasEndDate = v ?? false),
          title: Text(
            _hasEndDate
                ? Translator.t('rec_end_date')
                : Translator.t('rec_no_end_date'),
            style: TextStyle(color: colors.text, fontSize: 14),
          ),
          controlAffinity: ListTileControlAffinity.leading,
          contentPadding: EdgeInsets.zero,
          dense: true,
        ),
        if (_hasEndDate)
          TextField(
            controller: _endDateController,
            readOnly: true,
            onTap: () => _pickDate(_endDateController),
            decoration: InputDecoration(
              labelText: Translator.t('rec_end_date'),
              suffixIcon: Icon(
                Icons.calendar_today,
                color: colors.placeholderColor,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              filled: true,
              fillColor: colors.surface,
            ),
          ),
      ],
    );
  }

  void _showCreateTagDialog(PeadraColors colors) {
    showPeadraModal(
      context: context,
      builder: (ctx) => _CreateTagDialog(
        colors: colors,
        onTagCreated: (id) async {
          await _loadTags();
          if (mounted) {
            setState(() {
              _selectedTagId = id;
              _tagTouched = true;
              _autoTaggedId = null;
            });
          }
        },
      ),
    );
  }

  Widget _buildNotesField(PeadraColors colors) {
    return TextField(
      controller: _notesController,
      maxLines: 1,
      maxLength: 1000,
      decoration: InputDecoration(
        labelText: Translator.t('trans_notes'),
        hintText: Translator.t('hint_notes'),
        counterText: '',
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        filled: true,
        fillColor: colors.bg,
      ),
    );
  }
}

/// Rewrites typed or pasted commas as periods so an amount like "5,20"
/// becomes "5.20" and parses with a plain decimal point, whatever the
/// keyboard's locale decimal separator is.
class _CommaToDotFormatter extends TextInputFormatter {
  const _CommaToDotFormatter();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (!newValue.text.contains(',')) return newValue;
    final text = newValue.text.replaceAll(',', '.');
    return TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(
        offset: newValue.selection.baseOffset.clamp(0, text.length),
      ),
    );
  }
}

class _CreateTagDialog extends StatefulWidget {
  final PeadraColors colors;
  final Future<void> Function(String id) onTagCreated;

  const _CreateTagDialog({required this.colors, required this.onTagCreated});

  @override
  State<_CreateTagDialog> createState() => _CreateTagDialogState();
}

class _CreateTagDialogState extends State<_CreateTagDialog> {
  final _db = DatabaseManager.instance;
  final _nameController = TextEditingController();
  String _selectedColor = '#1976D2';

  @override
  void initState() {
    super.initState();
    _nameController.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = widget.colors;
    final tagColors = PeadraTheme.presetColors;

    return PeadraModal(
      title: Text(
        Translator.t('tag_create'),
        style: TextStyle(color: colors.text),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _nameController,
            maxLength: 50,
            autofocus: true,
            decoration: InputDecoration(
              labelText: Translator.t('tag_name'),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            Translator.t('tag_color'),
            style: TextStyle(color: colors.text, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: tagColors.map((c) {
              final isSelected = _selectedColor == c;
              return GestureDetector(
                onTap: () => setState(() => _selectedColor = c),
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: Color(int.parse(c.replaceFirst('#', '0xFF'))),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: isSelected ? colors.text : Colors.transparent,
                      width: 2,
                    ),
                  ),
                  child: isSelected
                      ? const Icon(Icons.check, color: Colors.white, size: 16)
                      : null,
                ),
              );
            }).toList(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(Translator.t('btn_cancel')),
        ),
        ElevatedButton(
          onPressed: _nameController.text.trim().isEmpty
              ? null
              : () async {
                  final name = _nameController.text.trim();
                  final id = await _db.createTag(
                    name: name,
                    color: _selectedColor,
                  );
                  if (id != null) await widget.onTagCreated(id);
                  if (context.mounted) Navigator.pop(context);
                },
          style: ElevatedButton.styleFrom(backgroundColor: colors.accent),
          child: Text(
            Translator.t('btn_save'),
            style: const TextStyle(color: Colors.white),
          ),
        ),
      ],
    );
  }
}
