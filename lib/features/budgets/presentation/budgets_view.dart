import 'dart:async';
import 'dart:math';

import 'package:decimal/decimal.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../../core/database/database_manager.dart';
import '../../../core/i18n/translator.dart';
import '../../../core/models/account.dart';
import '../../../core/models/goal.dart';
import '../../../core/models/tag.dart';
import '../../../core/providers/theme_provider.dart';
import '../../../core/responsive/responsive_layout.dart';
import '../../../core/services/currency_service.dart';
import '../../../core/theme/peadra_colors.dart';
import '../../../shared/widgets/peadra_modal.dart';
import '../../../shared/widgets/appear_animation.dart';
import '../../dashboard/presentation/dashboard_shell.dart';
import 'widgets/goal_dialog.dart';

class BudgetsView extends StatefulWidget {
  const BudgetsView({super.key});

  @override
  State<BudgetsView> createState() => _BudgetsViewState();
}

class _GoalShare {
  final BudgetGoal goal;
  final Decimal amount;

  _GoalShare(this.goal, this.amount);
}

class _GoalEntry {
  final BudgetGoal goal;
  final Decimal current;
  final Decimal upcoming;
  // For account goals: earmarked shares of the account's sub-account goals,
  // expressed in the account goal's currency.
  List<_GoalShare> shares = const [];
  // Display strings precomputed at load time so per-card builds don't
  // re-run formatAmount/formatDate on every build.
  final String currentStr;
  final String targetStr;
  final String remainingStr;
  final String overStr;

  _GoalEntry(this.goal, this.current, [Decimal? upcoming])
    : upcoming = upcoming ?? Decimal.zero,
      currentStr = CurrencyService.formatAmount(current, goal.currency),
      targetStr = CurrencyService.formatAmount(
        goal.targetAmount,
        goal.currency,
      ),
      remainingStr = CurrencyService.formatAmount(
        goal.targetAmount - current > Decimal.zero
            ? goal.targetAmount - current
            : Decimal.zero,
        goal.currency,
      ),
      overStr = CurrencyService.formatAmount(
        current - goal.targetAmount > Decimal.zero
            ? current - goal.targetAmount
            : Decimal.zero,
        goal.currency,
      );
}

class _BudgetsViewState extends State<BudgetsView> {
  final _db = DatabaseManager.instance;
  List<_GoalEntry> _entries = [];
  Map<String, Account> _accountsById = {};
  Map<String, Tag> _tagsById = {};
  bool _loading = true;
  String _today = '';
  StreamSubscription<void>? _remoteDataSub;
  // Bumped each time the view is re-entered after having been left; bars
  // fill animations key on it to replay on refocus while the loaded goals
  // stay in memory (see LazyKeepAliveStack).
  int _appearEpoch = 0;
  ValueNotifier<int>? _activationSignal;
  int? _lastReplayAt;

  @override
  void initState() {
    super.initState();
    _today = DateTime.now().toIso8601String().substring(0, 10);
    _loadData();
    _remoteDataSub = DatabaseManager.instance.onRemoteDataApplied.listen((_) {
      _loadData();
    });
    // The shell re-shows this cached view instead of remounting it (keep-
    // alive stack); listen so bars replay their fill on every refocus.
    // This view always sits at slot 2 of the shell's views list.
    final signal = LazyKeepAliveStack.activationSignals[2];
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
    // Goals/current values may have changed while another view was shown.
    _loadData();
    if (mounted) setState(() => _appearEpoch++);
  }

  @override
  void dispose() {
    _remoteDataSub?.cancel();
    _activationSignal?.removeListener(_onViewReactivated);
    super.dispose();
  }

  Future<void> _loadData() async {
    final results = await Future.wait([
      _db.getGoals(),
      _db.getAllAccounts(),
      _db.getAllTags(),
    ]);
    final goals = results[0] as List<BudgetGoal>;
    final accounts = results[1] as List<Account>;
    final tags = results[2] as List<Tag>;

    final currents = <String, Decimal>{};
    final upcomings = <String, Decimal>{};
    // Batch per-goal valuations concurrently instead of awaiting each
    // goal serially (each issues 1-3 queries plus rate lookups).
    Future<Decimal> safeCurrent(BudgetGoal g) async {
      if (g.id == null) return Decimal.zero;
      try {
        return await _db.getGoalCurrentValue(g);
      } catch (_) {
        return Decimal.zero;
      }
    }

    Future<Decimal> safeUpcoming(BudgetGoal g) async {
      if (g.id == null) return Decimal.zero;
      try {
        return await _db.getGoalUpcomingValue(g);
      } catch (_) {
        return Decimal.zero;
      }
    }

    final valued = await Future.wait([
      for (final goal in goals)
        Future.wait([safeCurrent(goal), safeUpcoming(goal)]),
    ]);
    for (var i = 0; i < goals.length; i++) {
      final id = goals[i].id;
      if (id == null) continue;
      currents[id] = valued[i][0];
      upcomings[id] = valued[i][1];
    }

    final entries = [
      for (final g in goals)
        if (g.id != null)
          _GoalEntry(
            g,
            currents[g.id!] ?? Decimal.zero,
            upcomings[g.id!] ?? Decimal.zero,
          ),
    ];
    // Attach each sub-account goal's earmark to its parent account goal, so
    // the account bar can show the allocated shares.
    final subEntries =
        entries.where((e) => e.goal.isSubAccount).toList();
    for (final entry in entries) {
      if (!entry.goal.isAccount) continue;
      final shares = <_GoalShare>[];
      for (final sub in subEntries) {
        if (sub.goal.accountId != entry.goal.accountId) continue;
        var amount = sub.current;
        if (sub.goal.currency != entry.goal.currency) {
          final rate = await _db.getExchangeRate(
            sub.goal.currency,
            entry.goal.currency,
          );
          amount = amount * Decimal.parse((rate ?? 1.0).toString());
        }
        if (amount > Decimal.zero) shares.add(_GoalShare(sub.goal, amount));
      }
      entry.shares = shares;
    }

    if (mounted) {
      setState(() {
        _accountsById = {
          for (final a in accounts)
            if (a.id != null) a.id!: a,
        };
        _tagsById = {
          for (final t in tags)
            if (t.id != null) t.id!: t,
        };
        _entries = entries;
        _today = DateTime.now().toIso8601String().substring(0, 10);
        _loading = false;
      });
    }
  }

  Color _goalColor(BudgetGoal goal, PeadraColors colors) {
    if (goal.isTotalAssets) return colors.accent;
    if (goal.isSubAccount) return _subGoalColor(goal);
    if (goal.isAccount) {
      final acct = goal.accountId == null
          ? null
          : _accountsById[goal.accountId];
      if (acct == null) return colors.placeholderColor;
      return PeadraTheme.hexToColor(acct.color);
    }
    final tag = goal.tagId == null ? null : _tagsById[goal.tagId];
    if (tag == null) return colors.placeholderColor;
    return PeadraTheme.hexToColor(tag.color);
  }

  /// Stable palette color per sub-account goal, so several earmarks in one
  /// account stay visually distinct (including on the parent's bar).
  Color _subGoalColor(BudgetGoal goal) {
    final seed = goal.id ?? goal.name ?? '';
    var hash = 0;
    for (final unit in seed.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    final palette = PeadraTheme.presetColors;
    return PeadraTheme.hexToColor(palette[hash % palette.length]);
  }

  String _goalTitle(BudgetGoal goal) {
    if (goal.isTotalAssets) return Translator.t('budget_type_total');
    if (goal.isAccount || goal.isSubAccount) {
      final acct = goal.accountId == null
          ? null
          : _accountsById[goal.accountId];
      if (goal.isSubAccount) {
        final name = (goal.name == null || goal.name!.isEmpty)
            ? Translator.t('budget_deleted_item')
            : goal.name!;
        return acct == null ? name : '$name · ${acct.name}';
      }
      return acct?.name ?? Translator.t('budget_deleted_item');
    }
    final tag = goal.tagId == null ? null : _tagsById[goal.tagId];
    final tagName = tag?.name ?? Translator.t('budget_deleted_item');
    final suffix = goal.isExpenseGoal
        ? Translator.t('trans_expense')
        : Translator.t('trans_income');
    return '$tagName · $suffix';
  }

  Future<void> _adjustSaved(_GoalEntry entry, {required bool withdraw}) async {
    final changed = await showGoalAdjustDialog(
      context,
      entry.goal,
      withdraw: withdraw,
    );
    if (changed == true) _loadData();
  }

  Future<void> _openGoalDialog({BudgetGoal? existing}) async {
    final saved = await showGoalDialog(context, existing: existing);
    if (saved == true) _loadData();
  }

  Future<void> _confirmDelete(_GoalEntry entry) async {
    final colors = PeadraTheme.getColors(
      context.read<ThemeProvider>().themeName,
    );
    final confirmed = await showPeadraModal<bool>(
      context: context,
      builder: (ctx) => PeadraModal(
        title: Text(
          Translator.t('budget_delete_goal'),
          style: TextStyle(color: colors.text),
        ),
        content: Text(
          Translator.t('budget_delete_confirm'),
          style: TextStyle(color: colors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(Translator.t('btn_cancel')),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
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
    if (confirmed == true && entry.goal.id != null) {
      await _db.deleteGoal(entry.goal.id!);
      _loadData();
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeName = context.watch<ThemeProvider>().themeName;
    final colors = PeadraTheme.getColors(themeName);
    final isPhone = ResponsiveLayout.isPhone(context);

    return Padding(
      padding: ResponsiveLayout.pagePaddingAll(context).copyWith(bottom: 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (isPhone) ...[
            Text(
              Translator.t('budget_title'),
              style: TextStyle(
                fontSize: 28,
                fontWeight: FontWeight.bold,
                color: colors.text,
              ),
            ),
            const SizedBox(height: 12),
            _buildSetGoalButton(colors),
          ] else ...[
            Row(
              children: [
                Text(
                  Translator.t('budget_title'),
                  style: TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.bold,
                    color: colors.text,
                  ),
                ),
                const Spacer(),
                _buildSetGoalButton(colors),
              ],
            ),
          ],
          const SizedBox(height: 16),
          Expanded(
            child: _loading
                ? Center(child: CircularProgressIndicator(color: colors.accent))
                : _entries.isEmpty
                ? Center(
                    child: Text(
                      Translator.t('budget_no_goals'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 16,
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.only(bottom: 12),
                    itemCount: _entries.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 12),
                    itemBuilder: (context, index) =>
                        _buildGoalCard(_entries[index], colors, index),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildSetGoalButton(PeadraColors colors) {
    return ElevatedButton.icon(
      onPressed: () => _openGoalDialog(),
      icon: const Icon(Icons.add, size: 18, color: Colors.white),
      label: Text(
        Translator.t('budget_set_goal'),
        style: const TextStyle(color: Colors.white),
      ),
      style: ElevatedButton.styleFrom(
        backgroundColor: colors.accent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    );
  }

  Widget _buildGoalCard(_GoalEntry entry, PeadraColors colors, int index) {
    final goal = entry.goal;
    final current = entry.current;
    final target = goal.targetAmount;
    final barColor = _goalColor(goal, colors);
    final title = _goalTitle(goal);

    double ratio = 0;
    if (target > Decimal.zero) {
      ratio = (current / target).toDouble();
    }
    final displayRatio = ratio.clamp(0.0, 1.0);
    final percent = (ratio * 100).toStringAsFixed(0);

    double upcomingRatio = 0;
    if (target > Decimal.zero && entry.upcoming > Decimal.zero) {
      upcomingRatio = (entry.upcoming / target).toDouble();
    }

    // Exceeded goals get a colored percentage: red when an expense goal
    // went over budget, green when an income/amount goal reached its target.
    final bool hasTarget = target > Decimal.zero;
    final bool expenseExceeded =
        goal.isExpenseGoal && hasTarget && current > target;
    final bool amountReached =
        !goal.isExpenseGoal && hasTarget && current >= target;
    final percentColor = expenseExceeded
        ? colors.error
        : (amountReached ? colors.success : colors.textSecondary);

    final currentStr = entry.currentStr;
    final targetStr = entry.targetStr;

    final deadlineStr = goal.effectiveDeadline(_today);
    final isOverdue = goal.isCustom && deadlineStr.compareTo(_today) < 0;
    String deadlineLabel;
    Color deadlineColor = colors.textSecondary;
    if (goal.isMonthly) {
      deadlineLabel = Translator.t(
        'budget_monthly_ends',
        params: {'date': Translator.formatDate(deadlineStr)},
      );
    } else if (isOverdue) {
      deadlineLabel = Translator.t(
        'budget_overdue',
        params: {'date': Translator.formatDate(deadlineStr)},
      );
      deadlineColor = colors.error;
    } else {
      deadlineLabel = Translator.t(
        'budget_due_on',
        params: {'date': Translator.formatDate(deadlineStr)},
      );
    }

    String statusLabel;
    Color statusColor = colors.textSecondary;
    if (goal.isExpenseGoal) {
      if (current <= target) {
        statusLabel = Translator.t(
          'budget_remaining',
          params: {'amount': entry.remainingStr},
        );
      } else {
        statusLabel = Translator.t(
          'budget_exceeded_by',
          params: {'amount': entry.overStr},
        );
        statusColor = colors.error;
      }
    } else {
      if (current >= target) {
        statusLabel = Translator.t('budget_reached');
        statusColor = colors.success;
      } else {
        statusLabel = Translator.t(
          'budget_remaining',
          params: {'amount': entry.remainingStr},
        );
      }
    }

    // Outdated custom goals expose their actions directly below the card;
    // sub-account goals always expose their fund actions.
    final showOverdueActions = goal.isCustom && isOverdue;
    final showActions = showOverdueActions || goal.isSubAccount;

    // Account goals also show how much of their progress is earmarked by
    // each sub-account goal.
    final barShares = <_GoalBarShare>[
      if (goal.isAccount && target > Decimal.zero)
        for (final share in entry.shares)
          _GoalBarShare(
            color: _goalColor(share.goal, colors),
            ratio: (share.amount / target).toDouble(),
          ),
    ];

    return Card(
      color: colors.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        color: barColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: colors.text,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      '$percent%',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: percentColor,
                      ),
                    ),
                    PopupMenuButton<String>(
                      tooltip: Translator.t('btn_menu'),
                      icon: Icon(
                        Icons.more_vert,
                        color: colors.placeholderColor,
                        size: 20,
                      ),
                      onSelected: (v) {
                        if (v == 'edit') {
                          _openGoalDialog(existing: goal);
                        } else if (v == 'delete') {
                          _confirmDelete(entry);
                        }
                      },
                      itemBuilder: (_) => [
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
                const SizedBox(height: 4),
                Text(
                  deadlineLabel,
                  style: TextStyle(fontSize: 12, color: deadlineColor),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  height: 10,
                  width: double.infinity,
                  // Keyed by the appear epoch: bumping it (view re-entered)
                  // recreates the wrapper so the left-to-right fill replays,
                  // while plain refreshes — same epoch — keep the settled bars.
                  child: BarFillAnimation(
                    key: ValueKey('fill:${goal.id ?? index}:$_appearEpoch'),
                    index: index,
                    builder: (context, t) => CustomPaint(
                      painter: _GoalBarPainter(
                        color: barColor,
                        current: displayRatio * t,
                        upcoming: upcomingRatio * t,
                        shares: barShares,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        Translator.t(
                          'budget_of_target',
                          params: {'current': currentStr, 'target': targetStr},
                        ),
                        style: TextStyle(
                          fontSize: 13,
                          color: colors.textSecondary,
                        ),
                      ),
                    ),
                    Text(
                      statusLabel,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: statusColor,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (showActions) _buildGoalActions(entry, colors, goal,
              showOverdue: showOverdueActions),
        ],
      ),
    );
  }

  /// Surface-colored footer attached to a goal card: fund actions for
  /// sub-account goals, clean-up actions for outdated custom goals.
  Widget _buildGoalActions(
    _GoalEntry entry,
    PeadraColors colors,
    BudgetGoal goal, {
    required bool showOverdue,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(top: BorderSide(color: colors.borderColor)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          if (goal.isSubAccount) ...[
            _footerAction(
              icon: Icons.add,
              label: Translator.t('budget_add_funds'),
              color: colors.text,
              onPressed: () => _adjustSaved(entry, withdraw: false),
            ),
            _footerAction(
              icon: Icons.remove,
              label: Translator.t('budget_withdraw_funds'),
              color: colors.text,
              onPressed: () => _adjustSaved(entry, withdraw: true),
            ),
          ],
          if (showOverdue) ...[
            _footerAction(
              icon: Icons.delete_outline,
              label: Translator.t('btn_delete'),
              color: colors.deleteColor,
              onPressed: () => _confirmDelete(entry),
            ),
            _footerAction(
              icon: Icons.edit_outlined,
              label: Translator.t('btn_edit'),
              color: colors.text,
              onPressed: () => _openGoalDialog(existing: goal),
            ),
          ],
        ],
      ),
    );
  }

  Widget _footerAction({
    required IconData icon,
    required String label,
    required Color color,
    required VoidCallback onPressed,
  }) {
    return TextButton.icon(
      onPressed: onPressed,
      icon: Icon(icon, size: 18, color: color),
      label: Text(label, style: TextStyle(color: color)),
    );
  }
}

/// One sub-account earmark to outline on an account goal's bar.
class _GoalBarShare {
  final Color color;
  final double ratio;

  const _GoalBarShare({required this.color, required this.ratio});
}

/// Progress bar with a solid segment for the current value and an outlined
/// segment projecting upcoming (future) transactions. The projection
/// continues the solid bar and is clamped to the track: it never overflows.
///
/// Account goals can also outline the shares earmarked by their sub-account
/// goals, each in that goal's color.
class _GoalBarPainter extends CustomPainter {
  final Color color;
  final double current;
  final double upcoming;
  final List<_GoalBarShare> shares;

  const _GoalBarPainter({
    required this.color,
    required this.current,
    required this.upcoming,
    this.shares = const [],
  });

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0) return;
    final radius = Radius.circular(h / 2);
    final track = RRect.fromRectAndRadius(Offset.zero & size, radius);
    canvas.drawRRect(track, Paint()..color = color.withValues(alpha: 0.2));

    final solidRatio = current.clamp(0.0, 1.0);
    final solidW = w * solidRatio;
    if (solidW > 0) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(0, 0, solidW, h), radius),
        Paint()..color = color,
      );
    }

    final projectionEnd = w * min(1.0, solidRatio + max(0.0, upcoming));
    // The outline starts inside the solid fill so both read as a single
    // continuous bar; the overlap is repainted with the solid color below.
    // Without solid progress it starts from the beginning of the track.
    const strokeWidth = 2.0;
    const inset = strokeWidth / 2;
    const overlap = 4.0;
    final outlineStart = max(0.0, solidW > 0 ? solidW - overlap : 0.0);
    if (projectionEnd - outlineStart > strokeWidth) {
      canvas.save();
      canvas.clipRRect(track);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(
            outlineStart + inset,
            inset,
            projectionEnd - outlineStart - strokeWidth,
            h - strokeWidth,
          ),
          Radius.circular(h / 2 - inset),
        ),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth,
      );
      if (solidW > 0) {
        canvas.drawRect(
          Rect.fromLTWH(outlineStart, 0, solidW - outlineStart, h),
          Paint()..color = color,
        );
      }
      canvas.restore();
    }

    // Painted after the projection so the overlap repaint above does not
    // leave a sliver of the account color at the end of the filled bar.
    if (shares.isNotEmpty && solidW > 0) {
      canvas.save();
      canvas.clipRRect(track);
      _paintShares(canvas, size, solidW);
      canvas.restore();
    }
  }

  /// Fills each earmarked share over the full bar height in its goal color,
  /// so the allocation stands out clearly against the account's fill.
  void _paintShares(Canvas canvas, Size size, double solidW) {
    var x = 0.0;
    for (final share in shares) {
      final end = min(solidW, x + size.width * share.ratio);
      if (end - x >= 1) {
        canvas.drawRect(
          Rect.fromLTWH(x, 0, end - x, size.height),
          Paint()..color = share.color,
        );
      }
      x = end;
      if (x >= solidW) break;
    }
  }

  @override
  bool shouldRepaint(covariant _GoalBarPainter old) =>
      old.color != color ||
      old.current != current ||
      old.upcoming != upcoming ||
      old.shares != shares;
}
